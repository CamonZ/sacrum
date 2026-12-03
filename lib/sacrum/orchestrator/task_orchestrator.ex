defmodule Sacrum.Orchestrator.TaskOrchestrator do
  @moduledoc """
  Gen_statem for driving a task through its entire workflow lifecycle.

  States:
  - :initializing - Load workflow graph from DB, build steps/transitions maps
  - :awaiting_execution - Request pool slot, wait for grant
  - :executing - Create StepExecution, subscribe to PubSub, wait for daemon completion
  - :retry_backoff - Wait without holding a slot before retrying a failed step
  - :transitioning - Select next step, advance task, release pool slot
  - :completed - Notify scheduler, stop
  - :failed - Release pool slot, stop

  Uses handle_event_function with state_enter enabled. Enter callbacks schedule
  :state_timeout so timeout handlers do the real work and can transition states.
  Registered via TaskRegistry: {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, task_id}}
  """

  @behaviour :gen_statem

  require Logger

  alias Sacrum.Orchestrator.FSMData
  alias Sacrum.Orchestrator.TaskOrchestrator.{Bootstrap, Effects, Transitions}

  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) do
    task_id = Keyword.fetch!(opts, :task_id)
    user_id = Keyword.fetch!(opts, :user_id)
    task_run_id = Keyword.get(opts, :task_run_id)

    :gen_statem.start_link(
      {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, task_id}},
      __MODULE__,
      {user_id, task_id, task_run_id},
      []
    )
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :task_id)},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :temporary,
      shutdown: 5000
    }
  end

  @impl :gen_statem
  def callback_mode do
    [:handle_event_function, :state_enter]
  end

  @impl :gen_statem
  def init(ids), do: {:ok, :initializing, ids}

  @impl :gen_statem
  def terminate(reason, state, data) do
    Logger.log(exit_level(reason), fn ->
      "[TaskOrchestrator] terminate reason=#{inspect(reason)} state=#{state} #{exit_context(data)}"
    end)

    if is_struct(data, FSMData), do: Effects.run(Transitions.leave(:stopped, data))
    :ok
  end

  defp exit_level(:normal), do: :info
  defp exit_level(:shutdown), do: :warning
  defp exit_level({:shutdown, _}), do: :warning
  defp exit_level(_), do: :error

  defp exit_context(%FSMData{} = data),
    do:
      "task=#{data.task.id} step=#{inspect(data.task.current_step_id)} execution=#{inspect(data.current_execution_id)} slot=#{inspect(data.slot_id)}"

  defp exit_context(ids), do: "initializing=#{inspect(ids)}"

  @impl :gen_statem
  def handle_event(:enter, _, state, _)
      when state in [:initializing, :executing, :awaiting_execution, :transitioning],
      do: {:keep_state_and_data, [{:state_timeout, 0, :run}]}

  def handle_event(:enter, _, :retry_backoff, _), do: :keep_state_and_data
  def handle_event(:enter, prev, state, data), do: transition(state, {:enter, prev}, data)

  def handle_event(:state_timeout, :run, :initializing, ids) do
    case Bootstrap.load(ids) do
      {:ok, data} -> apply_effects(:initializing, ids, {:initializing, data, [:load_workflow]})
      {:error, _reason} -> {:stop, :normal, ids}
    end
  end

  def handle_event(:state_timeout, {:wait_children, attempt}, :executing, data),
    do: apply_effects(:executing, data, {:executing, data, [{:wait_children, attempt}]})

  def handle_event(:state_timeout, event, state, data), do: transition(state, event, data)

  def handle_event(
        :info,
        %Phoenix.Socket.Broadcast{event: "step_execution_status_changed", payload: payload},
        state,
        data
      ),
      do: handle_event(:info, {:step_execution_status_changed, payload}, state, data)

  def handle_event(
        :info,
        {:step_execution_status_changed, %{id: id, status: status}},
        state,
        data
      ),
      do: transition(state, {:execution, id, status}, data)

  def handle_event(:info, {:execution_slot, ref, result}, state, data),
    do: transition(state, {:grant, ref, result}, data)

  def handle_event(type, content, state, _) do
    Logger.warning(
      "[TaskOrchestrator] Unhandled event type=#{inspect(type)} content=#{inspect(content)} state=#{state}"
    )

    :keep_state_and_data
  end

  defp transition(state, event, data),
    do: apply_effects(state, data, Transitions.handle(state, event, data))

  defp apply_effects(state, original, result) do
    case Effects.run(result) do
      {:stopped, data, []} -> {:stop, :normal, data}
      {^state, ^original, []} -> :keep_state_and_data
      {^state, data, []} -> {:keep_state, data}
      {^state, data, actions} -> {:keep_state, data, actions}
      {next, data, []} -> {:next_state, next, data}
      {next, data, actions} -> {:next_state, next, data, actions}
    end
  end
end
