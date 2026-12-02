defmodule Sacrum.Orchestrator.WorkflowGraph do
  @moduledoc """
  Load and query the workflow graph a TaskRun walks.

  TaskRun entry and workflow hops load one support snapshot after authorizing
  the workflow. The snapshot supplies both route validation and the lookup
  maps used for routing.
  """

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.FSMData
  alias Sacrum.Repo.RouteValidation
  alias Sacrum.Repo.Schemas.{Task, Workflow, WorkflowStep}
  alias Sacrum.Routing.{RouteValidator, SessionDirective}

  @enforce_keys [:workflow, :steps, :transitions, :transition_sessions]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          workflow: Workflow.t(),
          steps: %{optional(binary()) => WorkflowStep.t()},
          transitions: %{optional(binary()) => [binary()]},
          transition_sessions: %{optional({binary(), binary()}) => SessionDirective.resolved()}
        }

  @spec from_fsm_data(FSMData.t()) :: t()
  def from_fsm_data(data), do: struct!(__MODULE__, Map.take(data, @enforce_keys))

  @spec install(FSMData.t(), t()) :: FSMData.t()
  def install(data, graph), do: Map.merge(data, Map.from_struct(graph))

  @doc """
  Load a workflow and the step/transition maps the FSM walks.

  The maps come from the snapshot that was just validated, not from a
  second topology load. A hop to a different workflow is a new call.
  `transition_sessions` holds the resolved session directive of each edge
  that carries one, keyed by `{from_step_id, to_step_id}`.
  """
  @spec load_validated_workflow_and_graph(binary(), Task.t()) ::
          {:ok, t()} | {:error, term()}
  def load_validated_workflow_and_graph(user_id, task) do
    with {:ok, workflow} <-
           Accounts.Workflows.get_by(user_id, conditions: [id: task.workflow_id]) do
      load(workflow)
    end
  end

  @doc "Validates and loads the graph of an already authorized workflow."
  @spec load(Workflow.t()) :: {:ok, t()} | {:error, term()}
  def load(%Workflow{} = workflow) do
    with {:ok, snapshot} <- RouteValidation.load_snapshot(workflow.id),
         :ok <- RouteValidator.validate_snapshot(snapshot, [workflow.id]) do
      owner_graph(snapshot, workflow)
    end
  end

  @doc """
  Get the current step from the FSM data cache.

  Returns `{:ok, step}` or `{:error, :no_current_step | :step_not_found}`.
  """
  @spec get_current_step(FSMData.t()) ::
          {:ok, WorkflowStep.t()} | {:error, atom()}
  def get_current_step(%{task: %{current_step_id: nil}}), do: {:error, :no_current_step}

  def get_current_step(%{task: %{current_step_id: step_id}} = data), do: fetch_step(data, step_id)

  @spec fetch_step(t() | FSMData.t(), binary()) ::
          {:ok, WorkflowStep.t()} | {:error, :step_not_found}
  def fetch_step(%{steps: steps}, step_id) do
    case Map.fetch(steps, step_id) do
      {:ok, step} -> {:ok, step}
      :error -> {:error, :step_not_found}
    end
  end

  @doc """
  Get outgoing transitions for a step. Returns a list of destination step IDs.
  """
  @spec get_outgoing_transitions(t() | FSMData.t(), binary()) :: [binary()]
  def get_outgoing_transitions(data, from_step_id) do
    Map.get(data.transitions, from_step_id, [])
  end

  @spec transition_exists?(t() | FSMData.t(), binary(), binary()) :: boolean()
  def transition_exists?(data, from, to), do: to in get_outgoing_transitions(data, from)

  @doc """
  The session directive the `from_step_id -> to_step_id` edge enters its
  destination with. Returns the directive resolved at graph load time, or nil.
  """
  @spec transition_session(t() | FSMData.t(), binary(), binary()) ::
          {:ok, SessionDirective.resolved() | nil}
  def transition_session(data, from_step_id, to_step_id) do
    {:ok, Map.get(data.transition_sessions, {from_step_id, to_step_id})}
  end

  @doc """
  Select the single destination from a list of transitions.
  Returns error for zero or multiple.
  """
  @spec select_single_transition([binary()]) ::
          {:ok, binary()} | {:error, :no_outgoing_transitions | :multiple_outgoing_transitions}
  def select_single_transition([next_step_id]), do: {:ok, next_step_id}
  def select_single_transition([]), do: {:error, :no_outgoing_transitions}
  def select_single_transition(_multiple), do: {:error, :multiple_outgoing_transitions}

  @doc """
  Validate the destination of a transition when it is a stop step.

  Stop steps are run boundaries and therefore must have exactly one outgoing
  transition so that the next TaskRun has an unambiguous continuation.
  """
  @spec validate_stop_destination(t() | FSMData.t(), binary()) ::
          :ok
          | {:error, :step_not_found | :no_outgoing_transitions | :multiple_outgoing_transitions}
  def validate_stop_destination(data, step_id) do
    case Map.get(data.steps, step_id) do
      %WorkflowStep{step_type: :stop} ->
        data
        |> get_outgoing_transitions(step_id)
        |> select_single_transition()
        |> case do
          {:ok, _next_step_id} -> :ok
          {:error, reason} -> {:error, reason}
        end

      nil ->
        {:error, :step_not_found}

      _step ->
        :ok
    end
  end

  defp owner_graph(snapshot, %Workflow{} = workflow) do
    steps =
      for {id, step} <- snapshot.steps,
          step.workflow_id == workflow.id,
          into: %{},
          do: {id, %{step | workflow: workflow}}

    transitions =
      Map.new(steps, fn {id, _step} ->
        {id, Enum.map(Map.get(snapshot.step_edges, id, []), & &1.to_step_id)}
      end)

    session_edges =
      for {id, _step} <- steps,
          edge <- Map.get(snapshot.step_edges, id, []),
          not is_nil(edge.session),
          do: edge

    with {:ok, sessions} <- Enum.reduce_while(session_edges, {:ok, %{}}, &decode_session/2) do
      {:ok,
       %__MODULE__{
         workflow: %{workflow | workflow_steps: Map.values(steps)},
         steps: steps,
         transitions: transitions,
         transition_sessions: sessions
       }}
    end
  end

  defp decode_session(edge, {:ok, sessions}) do
    case SessionDirective.from_edge(edge.session, edge.to_step_id) do
      {:ok, directive} ->
        {:cont, {:ok, Map.put(sessions, {edge.from_step_id, edge.to_step_id}, directive)}}

      {:error, _} = error ->
        {:halt, error}
    end
  end
end
