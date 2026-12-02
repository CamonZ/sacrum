defmodule Sacrum.Orchestrator.ExecutionDispatcher do
  @moduledoc """
  Dispatches daemon-backed step executions.

  Creates a StepExecution row in "started" status for the current step with
  the step's rendered config (see `ExecutionConfig`), and broadcasts a
  run_step event to the daemon.

  The dispatcher is the single source of StepExecution row creation for
  llm_inference, structured_inference, and execute steps. A config that cannot
  be rendered (such as a missing Liquid script reference or an invalid
  execute script template) fails before any execution row is created.
  Deterministic route executions are created locally by the route handler. Transitions (advance_to_step, move_to_step) only update
  current_step_id; daemon-backed execution rows are created at dispatch time.

  Used by the TaskOrchestrator to dispatch workflow steps.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi

  alias Sacrum.Orchestrator.{
    ExecutionConfig,
    ExecutionEvents,
    ExecutionHistory,
    PromptContext,
    SessionBinding
  }

  alias Sacrum.Orchestrator.TaskRuns.{Failure, Lookup}
  alias Sacrum.Realtime.CommandBroadcaster
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config
  alias Sacrum.Routing.RouteMode
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus
  alias Sacrum.Tasks.Status

  @typep handoff :: map() | nil
  @doc """
  Creates a "started" StepExecution for the current step and broadcasts run_step
  to the daemon. Route steps are evaluated locally and cannot be dispatched.

  `handoff` is attached to the new row when present (typically supplied by the
  orchestrator from FSMData after a route step). The `:session` option is the
  route decision's session directive for an `llm_inference` destination;
  without one the execution starts a new conversation.

  When the TaskRun cursor is a failed execution of `step`, the new execution
  is its retry: it carries the failed attempt's handoff and conversation and
  ignores `handoff` and `:session`.

  With `:reuse_active`, competing callers adopt or replay the current visit.
  `:execution_id` may preallocate the proposed attempt. An optional `:subscribe`
  callback receives the actual topic ID before commit or replay, and the caller
  owns that subscription on success. `failure_owner: :orchestrator` delegates
  pre-dispatch failure marking to the FSM's failed-state entry.
  """
  @spec create_and_dispatch(
          Task.t(),
          WorkflowStep.t(),
          TaskRun.t(),
          map() | nil,
          keyword()
        ) ::
          {:ok, StepExecution.t()} | {:error, term()}
  def create_and_dispatch(task, step, task_run, handoff \\ nil, opts \\ []) do
    opts = Keyword.put_new_lazy(opts, :execution_id, &Ecto.UUID.generate/0)

    with :ok <- validate_dispatch_context(task, step, task_run),
         :ok <- validate_dispatchable_step(step),
         :ok <- validate_workflow(task),
         {:ok, run} <- Lookup.fetch(task_run.id),
         {:ok, action, execution} <- reserve(task, step, task_run, run, handoff, opts) do
      deliver(action, task, step, execution, task_run, opts)
    else
      {:error, reason} = error ->
        Logger.error("[ExecutionDispatcher] create_and_dispatch failed: #{inspect(reason)}")
        if opts[:failure_owner] != :orchestrator, do: mark_dispatch_failure(task_run.id, reason)
        error
    end
  end

  # Subscribe to the proposed cursor before taking the lock. If another caller
  # won the visit, discard the proposal and subscribe to the actual cursor
  # before rechecking its status. Rendering and PubSub stay outside the lock.
  defp reserve(task, step, snapshot, run, handoff, opts) do
    cursor = run.latest_step_execution_id && Repo.get(StepExecution, run.latest_step_execution_id)
    action = dispatch_action(cursor, step.id, snapshot, opts)
    id = if action == :dispatch, do: opts[:execution_id], else: cursor.id

    prepared =
      if action == :dispatch, do: prepare_execution(task, step, run, handoff, opts, cursor)

    proposal = %{id: id, cursor: cursor, prepared: prepared, run_version: run.updated_at}

    with :ok <- subscribe(opts, id) do
      case commit_proposal(task, step, snapshot, opts, proposal) do
        {:ok, %{action: action, execution: execution}} ->
          {:ok, action, execution}

        {:error, _, {:prepare_again, current}, _} ->
          unsubscribe(opts, id)
          reserve(task, step, snapshot, current, handoff, opts)

        {:error, _, reason, _} ->
          unsubscribe(opts, id)
          {:error, reason}
      end
    end
  end

  defp commit_proposal(task, step, snapshot, opts, proposal) do
    Multi.new()
    |> Multi.run(:locked_run, fn _, _ ->
      with {:ok, locked} <- Lookup.fetch_locked(snapshot.id),
           :ok <- validate_dispatch_context(task, step, locked),
           do: {:ok, locked}
    end)
    |> Multi.merge(fn %{locked_run: locked} ->
      reconcile(task, step, snapshot, opts, locked, proposal)
    end)
    |> Repo.transaction()
  end

  defp reconcile(task, step, snapshot, opts, locked, proposal) do
    current = locked_cursor(locked)
    action = dispatch_action(current, step.id, snapshot, opts)

    cond do
      action == :dispatch and fresh?(proposal, locked, current) ->
        build_dispatch(task, step, opts, locked, proposal.prepared)

      action != :dispatch and current.id == proposal.id ->
        Multi.new() |> Multi.put(:action, action) |> Multi.put(:execution, current)

      true ->
        Multi.error(Multi.new(), :execution, {:prepare_again, locked})
    end
  end

  defp fresh?(proposal, locked, current) do
    proposal.cursor == current and proposal.run_version == locked.updated_at and
      proposal.prepared != nil
  end

  defp build_dispatch(task, step, opts, locked, prepared) do
    with :ok <- validate_current_visit(task, step, opts),
         {:ok, changeset} <- prepared do
      commit_dispatch(task, locked, changeset)
    else
      {:error, reason} -> Multi.error(Multi.new(), :execution, reason)
    end
  end

  defp subscribe(opts, id) do
    if subscribe = opts[:subscribe], do: subscribe.(id), else: :ok
  end

  defp unsubscribe(opts, id) do
    if opts[:subscribe], do: ExecutionEvents.unsubscribe(id)
  end

  defp locked_cursor(%{latest_step_execution_id: nil}), do: nil

  defp locked_cursor(%{latest_step_execution_id: id}) do
    Repo.one!(from e in StepExecution, where: e.id == ^id, lock: "FOR UPDATE")
  end

  defp validate_current_visit(task, step, opts) do
    if opts[:reuse_active] && Repo.get!(Task, task.id).current_step_id != step.id,
      do: {:error, :stale_dispatch},
      else: :ok
  end

  defp dispatch_action(cursor, step_id, snapshot, opts) do
    reconcile? = Keyword.get(opts, :reuse_active, false)

    case cursor do
      %{step_id: ^step_id, status: "started"} ->
        :replay

      %{step_id: ^step_id, status: status}
      when status in ["queued", "in_progress", "cancelling"] ->
        :ok

      %{step_id: ^step_id, status: status}
      when reconcile? and status in ["cancelled", "stopped", "invalidated"] ->
        :ok

      %{step_id: ^step_id, status: "completed", advanced_at: nil} when reconcile? ->
        :ok

      %{step_id: ^step_id, status: "failed", id: id}
      when reconcile? and id != snapshot.latest_step_execution_id ->
        :ok

      _ ->
        :dispatch
    end
  end

  defp validate_dispatchable_step(%WorkflowStep{step_type: :stop}),
    do: {:error, :stop_step_not_dispatchable}

  defp validate_dispatchable_step(%WorkflowStep{step_type: :route} = step) do
    case RouteMode.routing_mode(step) do
      {:ok, {:deterministic, _program}} -> {:error, :configured_route_not_dispatchable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_dispatchable_step(_step), do: :ok

  @spec validate_workflow(map()) :: :ok | {:error, :no_workflow}
  defp validate_workflow(%{workflow_id: nil}), do: {:error, :no_workflow}
  defp validate_workflow(_task), do: :ok

  @spec validate_dispatch_context(Task.t(), WorkflowStep.t(), TaskRun.t()) ::
          :ok | {:error, term()}
  defp validate_dispatch_context(
         %Task{} = task,
         %WorkflowStep{} = step,
         %TaskRun{} = task_run
       ) do
    cond do
      task.user_id != step.user_id ->
        {:error, :step_user_mismatch}

      task.user_id != task_run.user_id ->
        {:error, :task_run_user_mismatch}

      task.project_id != task_run.project_id ->
        {:error, :task_run_project_mismatch}

      task.id != task_run.task_id ->
        {:error, :task_run_task_mismatch}

      not TaskRunStatus.stoppable?(task_run.status) ->
        {:error, {:task_run_not_dispatchable, task_run.status}}

      true ->
        :ok
    end
  end

  # The execution id is allocated up front because a new or forked
  # conversation is rooted at the execution itself. A retry is recognised from
  # the persisted cursor rather than FSM state so a restart retries the same
  # way.
  defp prepare_execution(task, step, task_run, handoff, opts, cursor) do
    execution_id = Keyword.fetch!(opts, :execution_id)
    failed = failed_attempt(cursor, step.id)
    handoff = if failed, do: failed.handoff, else: handoff

    with {:ok, config} <- render_config(task, step, task_run, handoff),
         {:ok, session} <- entry_session(task_run, step, failed, opts[:session], execution_id) do
      changeset =
        task
        |> execution_changeset(step, task_run, handoff, model_attrs(config))
        |> StepExecution.put_config(config)
        |> StepExecution.put_session(Map.put(session, :id, execution_id))

      {:ok, changeset}
    end
  end

  defp failed_attempt(%StepExecution{step_id: id, status: "failed"} = execution, id),
    do: execution

  defp failed_attempt(_, _), do: nil

  defp entry_session(_task_run, step, %StepExecution{} = failed, _directive, execution_id),
    do: {:ok, SessionBinding.retry(step, failed, execution_id)}

  defp entry_session(task_run, step, nil, directive, execution_id),
    do: SessionBinding.resolve(task_run, step, directive, execution_id)

  # Renders the step's config with the execution context; a template that
  # cannot be rendered fails the dispatch before any execution row exists.
  @spec render_config(Task.t(), WorkflowStep.t(), TaskRun.t(), handoff()) ::
          {:ok, Config.t()} | {:error, term()}
  defp render_config(task, step, task_run, handoff) do
    execution = execution_struct(task, step, task_run, handoff, %{})
    execution_data = ExecutionHistory.build_execution_data(task, execution, task_run)
    context = PromptContext.build_context(task, execution_data, step, task_run)

    with {:error, reason} <- ExecutionConfig.render(step, context) do
      {:error, {:config_render_failed, reason}}
    end
  end

  defp commit_dispatch(task, task_run, changeset) do
    Multi.new()
    |> Multi.put(:action, :dispatch)
    |> Multi.insert(:execution, changeset)
    |> Multi.update(:run, fn %{execution: execution} ->
      TaskRun.update_changeset(task_run, %{
        status: :executing,
        latest_step_execution_id: execution.id
      })
    end)
    |> Multi.update(:task, task_dispatch_changeset(task, DateTime.utc_now()))
  end

  defp deliver(:ok, _task, _step, execution, _run, _opts), do: {:ok, execution}

  defp deliver(_action, task, step, execution, run, opts) do
    case broadcast_dispatch(task, step, execution, run) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        unsubscribe(opts, execution.id)
        fail_delivery(run.id, execution.id, reason)
    end
  end

  # A competing dispatcher may have delivered the same execution successfully.
  # Only the still-started current cursor may be failed by this broadcast.
  defp fail_delivery(run_id, execution_id, reason) do
    multi =
      Multi.new()
      |> Multi.run(:run, fn _, _ -> Lookup.fetch_locked(run_id) end)
      |> Multi.merge(fn %{run: run} ->
        case {TaskRunStatus.stoppable?(run.status), locked_cursor(run)} do
          {true, %{id: ^execution_id, status: "started"} = execution} ->
            Multi.new()
            |> Multi.update(:failed_run, Failure.changeset(run, {:dispatch_failed, reason}, %{}))
            |> Multi.update(
              :failed_execution,
              StepExecution.update_changeset(
                execution,
                %{status: "failed", output: "dispatch failed: #{inspect(reason)}"}
              )
            )

          _ ->
            Multi.error(Multi.new(), :failed_execution, :stale_dispatch)
        end
      end)

    case Repo.transaction(multi) do
      {:ok, %{failed_execution: failed}} ->
        ExecutionEvents.broadcast_status_changed(failed)
        {:error, reason}

      {:error, _, error, _} ->
        {:error, error}
    end
  end

  defp model_attrs(%Config.StructuredInference{provider: provider, model: model}),
    do: %{model: model, model_provider: provider}

  defp model_attrs(_config), do: %{}

  @spec execution_changeset(Task.t(), WorkflowStep.t(), TaskRun.t(), handoff(), map()) ::
          Ecto.Changeset.t()
  defp execution_changeset(task, step, task_run, handoff, overrides) do
    task
    |> execution_struct(step, task_run, handoff, overrides)
    |> StepExecution.create_changeset(execution_attrs(task, step, task_run, handoff, overrides))
  end

  @spec execution_struct(Task.t(), WorkflowStep.t(), TaskRun.t(), handoff(), map()) ::
          StepExecution.t()
  defp execution_struct(task, step, task_run, handoff, overrides) do
    attrs = execution_attrs(task, step, task_run, handoff, overrides)

    %StepExecution{
      user_id: task.user_id,
      project_id: task.project_id,
      task_id: task.id,
      task_run_id: task_run.id,
      workflow_id: task.workflow_id,
      step_id: step.id,
      step_name: step.name,
      step_type: step.step_type,
      status: attrs.status,
      handoff: attrs[:handoff],
      output: attrs[:output]
    }
  end

  @spec execution_attrs(Task.t(), WorkflowStep.t(), TaskRun.t(), handoff(), map()) :: map()
  defp execution_attrs(task, step, task_run, handoff, overrides) do
    attrs =
      Map.merge(
        %{
          task_id: task.id,
          task_run_id: task_run.id,
          workflow_id: task.workflow_id,
          step_id: step.id,
          step_name: step.name,
          step_type: step.step_type,
          harness: step.harness,
          status: "started"
        },
        overrides
      )

    if is_map(handoff), do: Map.put(attrs, :handoff, handoff), else: attrs
  end

  @spec task_dispatch_changeset(Task.t(), DateTime.t()) :: Ecto.Changeset.t()
  defp task_dispatch_changeset(task, now) do
    changes = if is_nil(task.started_at), do: %{started_at: now}, else: %{}

    task
    |> Ecto.Changeset.change(changes)
    |> Status.put_status()
  end

  @spec broadcast_dispatch(Task.t(), WorkflowStep.t(), StepExecution.t(), TaskRun.t()) ::
          {:ok, StepExecution.t()} | {:error, term()}
  defp broadcast_dispatch(task, step, execution, task_run) do
    Logger.info(
      "[ExecutionDispatcher] Dispatching execution=#{execution.id} step=#{step.name} " <>
        "task=#{task.id} task_run=#{task_run.id} step_type=#{step.step_type}"
    )

    with :ok <-
           CommandBroadcaster.broadcast_run_step(
             %{execution: execution, step: step, task: task},
             Task.workspace_daemon(task)
           ) do
      {:ok, execution}
    end
  end

  @spec mark_dispatch_failure(term(), term()) ::
          :ok | {:ok, TaskRun.t() | :unchanged} | {:error, term()}
  defp mark_dispatch_failure(_task_run, reason)
       when reason in [
              :stale_dispatch,
              :step_user_mismatch,
              :task_run_user_mismatch,
              :task_run_project_mismatch,
              :task_run_task_mismatch
            ],
       do: :ok

  defp mark_dispatch_failure(_task_run_or_id, {:task_run_not_dispatchable, _status}), do: :ok

  defp mark_dispatch_failure(_task_run_or_id, :stop_step_not_dispatchable), do: :ok

  defp mark_dispatch_failure(_task_run_or_id, :configured_route_not_dispatchable), do: :ok

  defp mark_dispatch_failure(_task_run_or_id, :route_config_required), do: :ok

  defp mark_dispatch_failure(task_run, reason) do
    Failure.mark_if_active(task_run, {:dispatch_failed, reason})
  end
end
