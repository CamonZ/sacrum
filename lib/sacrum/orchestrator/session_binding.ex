defmodule Sacrum.Orchestrator.SessionBinding do
  @moduledoc """
  Resolves how an `llm_inference` execution enters a provider conversation.

  The route decision that led to the step carries the directive (see
  `RouteAudit.session/1`); entering without one starts a new conversation.

  A conversation is the set of a TaskRun's executions sharing a
  `conversation_root_execution_id`: a new or forked execution is its own
  root, and a resumed execution copies its source's root. Resume and fork
  name a step: its conversation is the one its latest completed execution
  belongs to, and the source turn is that conversation's latest completed
  execution with a `native_session_id`, whichever step added it. There is no
  separate registry, and failed executions are never selected.

  The conversation is searched in the current TaskRun unless the directive
  carries a `task_run_id`, which only the engine sets: on a run's entry
  directive (`TaskRun.entry_session`) it names the run that stopped at a stop
  step or a child run's parent. No other run is ever searched.

  A retry continues exactly as its failed attempt did, from the same source
  turn (see `retry/3`).
  """

  import Ecto.Query

  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun, WorkflowStep}

  alias Sacrum.Routing.SessionDirective

  @type resolution :: %{
          resume_session_id: String.t() | nil,
          conversation_root_execution_id: Ecto.UUID.t() | nil,
          forked_from_execution_id: Ecto.UUID.t() | nil
        }
  @type error ::
          SessionDirective.invalid()
          | {:session_not_found, Ecto.UUID.t()}
          | {:session_harness_unsupported, %{step_id: Ecto.UUID.t(), harness: String.t() | nil}}
          | {:session_harness_mismatch,
             %{step_id: Ecto.UUID.t(), bound: String.t() | nil, step: String.t() | nil}}
          | {:session_provider_mismatch,
             %{
               step_id: Ecto.UUID.t(),
               harness: String.t() | nil,
               bound: String.t() | nil,
               step: String.t() | nil
             }}
          | {:session_requires_llm_inference, Ecto.UUID.t()}

  @none %{
    resume_session_id: nil,
    conversation_root_execution_id: nil,
    forked_from_execution_id: nil
  }

  @doc """
  Returns the conversation fields for execution `execution_id` of `step`.
  Steps other than `llm_inference` have none, and a resume or fork directive
  on one fails rather than being dropped.
  """
  @spec resolve(
          TaskRun.t(),
          WorkflowStep.t(),
          SessionDirective.resolved() | map() | nil,
          Ecto.UUID.t()
        ) ::
          {:ok, resolution()} | {:error, error()}
  def resolve(task_run, step, session, execution_id) do
    with {:ok, directive} <- SessionDirective.parse(session) do
      turn =
        if step.step_type == :llm_inference and continues?(directive) and
             WorkflowStep.supports_session_routing?(step.harness) do
          fetch_latest_turn(task_run, directive.task_run_id || task_run.id, directive.step_id)
        end

      resolve_turn(step, directive, turn, execution_id)
    end
  end

  @doc "Whether a parsed dispatch directive continues an existing conversation."
  @spec continues?(SessionDirective.resolved() | nil) :: boolean()
  def continues?(%SessionDirective{mode: mode}) when mode in [:resume, :fork], do: true
  def continues?(_directive), do: false

  @doc "Resolves a parsed directive against the source turn, without database access."
  @spec resolve_turn(
          WorkflowStep.t(),
          SessionDirective.resolved() | nil,
          map() | nil,
          Ecto.UUID.t()
        ) ::
          {:ok, resolution()} | {:error, error()}
  def resolve_turn(step, %SessionDirective{mode: mode, step_id: source}, turn, execution_id)
      when mode in [:resume, :fork] do
    cond do
      step.step_type != :llm_inference ->
        {:error, {:session_requires_llm_inference, step.id}}

      not WorkflowStep.supports_session_routing?(step.harness) ->
        {:error, {:session_harness_unsupported, %{step_id: step.id, harness: step.harness}}}

      is_nil(turn) ->
        {:error, {:session_not_found, source}}

      true ->
        resolve_compatible_turn(step, mode, source, turn, execution_id)
    end
  end

  def resolve_turn(%WorkflowStep{step_type: :llm_inference}, _directive, _turn, execution_id),
    do: {:ok, %{@none | conversation_root_execution_id: execution_id}}

  def resolve_turn(_step, _directive, _turn, _execution_id), do: {:ok, @none}

  defp resolve_compatible_turn(step, mode, source, turn, execution_id) do
    source_pair = {turn.harness, turn_provider(turn)}
    dest_pair = {step.harness, WorkflowStep.configured_provider(step)}

    case WorkflowStep.session_compatibility(source_pair, dest_pair) do
      :ok ->
        {:ok, continuation(mode, turn, execution_id)}

      {:error, {:harness_unsupported, :source, harness}} ->
        {:error, {:session_harness_unsupported, %{step_id: source, harness: harness}}}

      {:error, {:harness_mismatch, bound, step_harness}} ->
        {:error,
         {:session_harness_mismatch, %{step_id: source, bound: bound, step: step_harness}}}

      {:error, {:provider_mismatch, bound, step_provider}} ->
        {:error,
         {:session_provider_mismatch,
          %{step_id: source, harness: step.harness, bound: bound, step: step_provider}}}
    end
  end

  defp turn_provider(turn) do
    WorkflowStep.normalize_provider(Map.get(turn, :provider)) ||
      WorkflowStep.normalize_provider(Map.get(turn, :model_provider)) ||
      WorkflowStep.configured_provider(Map.get(turn, :config))
  end

  defp continuation(:resume, turn, _execution_id) do
    %{
      @none
      | resume_session_id: turn.native_session_id,
        conversation_root_execution_id: turn.root
    }
  end

  defp continuation(:fork, turn, execution_id) do
    %{
      resume_session_id: turn.native_session_id,
      conversation_root_execution_id: execution_id,
      forked_from_execution_id: turn.id
    }
  end

  @doc """
  Returns the conversation fields for execution `execution_id` retrying
  `failed`: the same pinned `resume_session_id`, staying in a resumed
  conversation, and rooted at itself when the failed attempt was a new or
  forked one.
  """
  @spec retry(WorkflowStep.t(), StepExecution.t(), Ecto.UUID.t()) :: resolution()
  def retry(%WorkflowStep{step_type: :llm_inference}, failed, execution_id),
    do: retry_resolution(failed, execution_id)

  def retry(_step, _failed, _execution_id), do: @none

  # An attempt recorded before conversations were tracked starts a new one.
  defp retry_resolution(%StepExecution{conversation_root_execution_id: nil}, execution_id),
    do: %{@none | conversation_root_execution_id: execution_id}

  defp retry_resolution(
         %StepExecution{id: id, conversation_root_execution_id: id} = failed,
         execution_id
       ) do
    %{
      resume_session_id: failed.resume_session_id,
      conversation_root_execution_id: execution_id,
      forked_from_execution_id: failed.forked_from_execution_id
    }
  end

  defp retry_resolution(%StepExecution{} = failed, _execution_id) do
    %{
      @none
      | resume_session_id: failed.resume_session_id,
        conversation_root_execution_id: failed.conversation_root_execution_id
    }
  end

  @doc """
  Finds the latest provider turn in the source step's conversation, scoped to the run's tenant.
  Its latest completed execution picks the conversation even when that execution has no native ID.
  """
  @spec fetch_latest_turn(TaskRun.t(), Ecto.UUID.t(), Ecto.UUID.t()) :: map() | nil
  def fetch_latest_turn(scope, task_run_id, step_id) do
    completed = completed(scope, task_run_id)

    root =
      completed
      |> where([e], e.step_id == ^step_id)
      |> limit(1)
      |> select([e], e.conversation_root_execution_id)

    completed
    |> where([e], not is_nil(e.native_session_id))
    |> where([e], e.conversation_root_execution_id in subquery(root))
    |> limit(1)
    |> select([e], %{
      id: e.id,
      root: e.conversation_root_execution_id,
      native_session_id: e.native_session_id,
      harness: e.harness,
      model_provider: e.model_provider,
      config: e.config
    })
    |> Repo.one()
    |> normalize_turn()
  end

  defp normalize_turn(nil), do: nil

  defp normalize_turn(turn) do
    provider =
      WorkflowStep.normalize_provider(turn.model_provider) ||
        WorkflowStep.configured_provider(turn.config)

    %{
      id: turn.id,
      root: turn.root,
      native_session_id: turn.native_session_id,
      harness: turn.harness,
      provider: provider
    }
  end

  defp completed(scope, task_run_id) do
    StepExecution
    |> where(
      [e],
      e.user_id == ^scope.user_id and e.project_id == ^scope.project_id and
        e.task_run_id == ^task_run_id and e.status == "completed" and
        not is_nil(e.conversation_root_execution_id)
    )
    |> order_by([e], desc: e.inserted_at, desc: e.id)
  end
end
