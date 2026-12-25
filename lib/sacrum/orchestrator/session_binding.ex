defmodule Sacrum.Orchestrator.SessionBinding do
  @moduledoc """
  Resolves how an `llm_inference` execution enters a provider conversation.

  The route decision that led to the step carries the directive (see
  `RouteAudit.session/1`); entering without one starts a new conversation.

  A conversation is the set of executions sharing a
  `conversation_root_execution_id`: a new or forked execution is its own
  root, and a resumed execution copies its source's root. Resume and fork
  name a step: its conversation is the one its latest completed execution
  belongs to, and the source turn is that conversation's latest completed
  execution with a `native_session_id`, whichever step added it. There is no
  separate registry, and failed executions are never selected.

  The conversation is searched in the current TaskRun unless the directive
  carries a `task_run_id`, which only the engine sets: on a run's entry
  directive (`TaskRun.entry_session`) it names the run that stopped at a stop
  step or a child run's parent. Unlinked strict resume can also search
  earlier terminal runs of the same ticket.

  A retry continues exactly as its failed attempt did, from the same source
  turn (see `retry/3`).
  """

  import Ecto.Query

  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun, WorkflowStep}

  alias Sacrum.Routing.SessionDirective
  alias Sacrum.TaskRuns.Status

  @type resolution :: %{
          resume_session_id: String.t() | nil,
          conversation_root_execution_id: Ecto.UUID.t() | nil,
          forked_from_execution_id: Ecto.UUID.t() | nil
        }
  @type error ::
          SessionDirective.invalid()
          | {:session_lookup_failed, Ecto.UUID.t()}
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
      if step.step_type == :llm_inference and continues?(directive) and
           WorkflowStep.supports_session_routing?(step.harness) do
        resolve_source(task_run, step, directive, execution_id)
      else
        resolve_turn(step, directive, nil, execution_id)
      end
    end
  end

  @doc "Whether a parsed dispatch directive continues an existing conversation."
  @spec continues?(SessionDirective.resolved() | nil) :: boolean()
  def continues?(%SessionDirective{mode: mode}) when mode in [:resume, :resume_or_new, :fork],
    do: true

  def continues?(_directive), do: false

  @doc "Resolves a parsed directive against the source turn, without database access."
  @spec resolve_turn(
          WorkflowStep.t(),
          SessionDirective.resolved() | nil,
          map() | nil | {:absent, map()} | :unauthorized | :lookup_failed,
          Ecto.UUID.t()
        ) ::
          {:ok, resolution()} | {:error, error()}
  def resolve_turn(step, %SessionDirective{mode: mode, step_id: source}, turn, execution_id)
      when mode in [:resume, :resume_or_new, :fork] do
    cond do
      step.step_type != :llm_inference ->
        {:error, {:session_requires_llm_inference, step.id}}

      not WorkflowStep.supports_session_routing?(step.harness) ->
        {:error, {:session_harness_unsupported, %{step_id: step.id, harness: step.harness}}}

      match?({:absent, _}, turn) and mode == :resume_or_new ->
        {:absent, configured} = turn
        resolve_compatible_turn(step, :new, source, configured, execution_id)

      turn == :lookup_failed ->
        {:error, {:session_lookup_failed, source}}

      not usable?(turn) ->
        {:error, {:session_not_found, source}}

      true ->
        resolve_compatible_turn(step, mode, source, turn, execution_id)
    end
  end

  def resolve_turn(%WorkflowStep{step_type: :llm_inference}, _directive, _turn, execution_id),
    do: {:ok, %{@none | conversation_root_execution_id: execution_id}}

  def resolve_turn(_step, _directive, _turn, _execution_id), do: {:ok, @none}

  defp usable?(%{native_session_id: id, root: root}) when is_binary(id) and not is_nil(root),
    do: String.trim(id) != ""

  defp usable?(_observation), do: false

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

  defp continuation(:new, _source, execution_id),
    do: %{@none | conversation_root_execution_id: execution_id}

  defp continuation(mode, turn, _execution_id) when mode in [:resume, :resume_or_new] do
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

  defp resolve_source(
         run,
         step,
         %SessionDirective{mode: :resume, task_run_id: nil} = directive,
         id
       ) do
    history = strict_history(run, directive.step_id)
    resolve_history(step, directive, history, id)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      resolve_turn(step, directive, :lookup_failed, id)
  end

  defp resolve_source(run, step, directive, id),
    do: resolve_turn(step, directive, observe(run, directive), id)

  @doc """
  Resolves scoped completed sources in descending execution timestamp and UUID order.
  The newest current source is binding even if its conversation is unusable.
  If no prior turn qualifies, retain the newest failure for diagnostics.
  """
  @spec resolve_history(
          WorkflowStep.t(),
          SessionDirective.resolved(),
          [%{current: boolean(), turn: map() | nil}],
          Ecto.UUID.t()
        ) :: {:ok, resolution()} | {:error, error()}
  def resolve_history(
        step,
        %SessionDirective{mode: :resume, task_run_id: nil} = directive,
        history,
        id
      ) do
    case Enum.find(history, & &1.current) do
      nil ->
        resolve_prior(history, step, directive, id)

      current ->
        resolve_turn(step, directive, current.turn, id)
    end
  end

  defp resolve_prior(history, step, directive, id) do
    result =
      Enum.reduce_while(history, nil, fn candidate, failure ->
        case resolve_turn(step, directive, candidate.turn, id) do
          {:ok, _} = success -> {:halt, success}
          error -> {:cont, failure || error}
        end
      end)

    result || resolve_turn(step, directive, nil, id)
  end

  defp ticket_completions(run) do
    from e in StepExecution,
      where:
        e.user_id == ^run.user_id and e.project_id == ^run.project_id and
          e.task_id == ^run.task_id and e.status == "completed",
      order_by: [desc: e.inserted_at, desc: e.id]
  end

  # A left lateral join keeps missing roots/turns visible. A native turn may
  # come from another step, but must belong to the selected run and ticket.
  defp strict_history(run, source) do
    turn =
      from t in ticket_completions(run),
        where:
          t.task_run_id == parent_as(:source).task_run_id and
            t.conversation_root_execution_id == parent_as(:source).conversation_root_execution_id,
        where: not is_nil(t.native_session_id),
        limit: 1,
        select: %{
          id: t.id,
          root: t.conversation_root_execution_id,
          native_session_id: t.native_session_id,
          harness: t.harness,
          model_provider: t.model_provider,
          config: t.config
        }

    query =
      from(e in ticket_completions(run),
        as: :source,
        join: r in TaskRun,
        on:
          r.id == e.task_run_id and r.task_id == e.task_id and
            r.project_id == e.project_id and r.user_id == e.user_id,
        left_lateral_join: t in subquery(turn),
        on: true,
        where: e.step_id == ^source,
        select: %{current: r.id == ^run.id, turn: t}
      )

    Repo.all(eligible_runs(query, run))
  end

  defp eligible_runs(query, run) do
    from [_, r] in query,
      join: current in TaskRun,
      on:
        current.id == ^run.id and current.user_id == r.user_id and
          current.project_id == r.project_id and current.task_id == r.task_id,
      where:
        r.id == current.id or
          (r.status in ^Status.terminal_statuses() and
             (r.inserted_at < current.inserted_at or
                (r.inserted_at == current.inserted_at and r.id < current.id)))
  end

  # Only an authorized run and source can witness absence. Keep the left
  # join so a completed execution with a missing root is still observed.
  defp observe(run, %SessionDirective{mode: :resume_or_new} = directive) do
    run_id = directive.task_run_id || run.id
    source = directive.step_id

    latest =
      run
      |> completed(run_id)
      |> where([e], e.step_id == ^source)
      |> limit(1)

    query =
      from r in TaskRun,
        join: s in WorkflowStep,
        on: s.id == ^source and s.project_id == r.project_id and s.user_id == r.user_id,
        left_join: e in subquery(latest),
        on: e.task_run_id == r.id,
        where:
          r.id == ^run_id and r.user_id == ^run.user_id and r.project_id == ^run.project_id and
            r.task_id == ^run.task_id,
        where: s.step_type == :llm_inference,
        select: {map(s, [:harness, :config]), e.id, e.conversation_root_execution_id}

    query
    |> authorize_link(run, directive)
    |> Repo.one()
    |> observation(run, run_id)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> :lookup_failed
  end

  defp observe(run, directive),
    do: fetch_latest_turn(run, directive.task_run_id || run.id, directive.step_id)

  defp authorize_link(query, _run, %{task_run_id: nil}), do: query

  defp authorize_link(query, run, directive) do
    from r in query,
      join: current in TaskRun,
      on:
        current.id == ^run.id and current.user_id == r.user_id and
          current.project_id == r.project_id and current.task_id == r.task_id,
      where:
        current.entry_session == ^SessionDirective.encode(directive) and
          is_nil(current.latest_step_execution_id),
      where:
        r.id != current.id and r.outcome_kind == "run_boundary" and
          r.outcome_context["reason"] == "stop_step"
  end

  defp observation(nil, _run, _run_id), do: :unauthorized
  defp observation({source, nil, nil}, _run, _run_id), do: {:absent, source}
  defp observation({_source, _id, nil}, _run, _run_id), do: nil

  defp observation({_source, _id, root}, run, run_id) do
    run
    |> completed(run_id)
    |> where([e], e.conversation_root_execution_id == ^root)
    |> latest_native_turn()
  end

  @doc """
  Finds the latest provider turn in the source step's conversation, scoped to the run's tenant.
  Its latest completed execution picks the conversation even when that execution has no native ID.
  """
  @spec fetch_latest_turn(TaskRun.t(), Ecto.UUID.t(), Ecto.UUID.t()) :: map() | nil
  def fetch_latest_turn(scope, task_run_id, step_id) do
    completed =
      where(completed(scope, task_run_id), [e], not is_nil(e.conversation_root_execution_id))

    root =
      completed
      |> where([e], e.step_id == ^step_id)
      |> limit(1)
      |> select([e], e.conversation_root_execution_id)

    completed
    |> where([e], e.conversation_root_execution_id in subquery(root))
    |> latest_native_turn()
  end

  defp latest_native_turn(query) do
    query
    |> where([e], not is_nil(e.native_session_id))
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
        e.task_run_id == ^task_run_id and e.status == "completed"
    )
    |> order_by([e], desc: e.inserted_at, desc: e.id)
  end
end
