defmodule Sacrum.Orchestrator.ExecutionDispatcher do
  @moduledoc """
  Prepares rendered execution changesets, reconciles the TaskRun cursor under
  lock, and delivers committed attempts to their assigned daemon.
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

  alias Sacrum.Orchestrator.TaskRuns.{Failure, Lookup, Root}
  alias Sacrum.Realtime.CommandBroadcaster
  alias Sacrum.Repo
  alias Sacrum.Repo.ProjectLocations
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config
  alias Sacrum.Routing.RouteMode
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus
  alias Sacrum.Tasks.{Placement, Status}

  # Evidence for these can return, so the run keeps its machine and waits.
  @awaited_evidence [
    :missing_execution_profile,
    :placement_policy_unmet,
    :dependency_inputs_unavailable
  ]

  @typep handoff :: map() | nil
  @doc """
  Dispatches a daemon step, marking standalone preparation failures on its run.
  A failed cursor supplies its handoff and session on retry. With `:reuse_active`,
  competing callers adopt or replay the current visit.
  """
  @spec create_and_dispatch(Task.t(), WorkflowStep.t(), TaskRun.t(), handoff(), keyword()) ::
          {:ok, StepExecution.t()} | {:error, term()}
  def create_and_dispatch(task, step, run, handoff \\ nil, opts \\ []) do
    case reserve(task, step, run, handoff, opts) do
      {:ok, action, execution} ->
        case deliver(action, task, step, execution, run) do
          {:failed_run, reason} -> {:error, reason}
          result -> result
        end

      {:error, reason} = error ->
        Logger.error("[ExecutionDispatcher] create_and_dispatch failed: #{inspect(reason)}")
        mark_dispatch_failure(run.id, reason)
        error
    end
  end

  @type action :: :ok | :dispatch | :replay

  @doc "Commits or adopts an attempt. The caller can subscribe to its actual ID before delivery."
  @spec reserve(Task.t(), WorkflowStep.t(), TaskRun.t(), handoff(), keyword()) ::
          {:ok, action(), StepExecution.t()} | {:error, term()}
  def reserve(task, step, snapshot, handoff, opts) do
    with :ok <- validate_dispatch_context(task, step, snapshot),
         :ok <- validate_dispatchable_step(step),
         :ok <- validate_workflow(task),
         {:ok, run} <- Lookup.fetch(snapshot.id),
         {:ok, cursor} <- cursor(run) do
      prepared =
        if dispatch_action(cursor, step.id, snapshot, opts) == :dispatch do
          prepare_execution(task, step, run, handoff, opts, cursor)
        end

      # A competing reconciler may already have dispatched this step
      # successfully even when our own proposed configuration failed.
      if match?({:error, _}, prepared) and !opts[:reuse_active] do
        prepared
      else
        commit(task, step, snapshot, {run.updated_at, cursor, prepared}, opts)
      end
    end
  end

  defp commit(task, step, snapshot, {version, cursor, prepared}, opts) do
    multi =
      Multi.new()
      |> Multi.run(:locked_run, fn _, _ -> Lookup.fetch_locked(snapshot.id) end)
      |> Multi.run(:cursor, fn _, %{locked_run: locked} ->
        with :ok <- validate_dispatch_context(task, step, locked), do: cursor(locked, :locked)
      end)
      |> Multi.merge(fn %{locked_run: locked, cursor: current} ->
        case dispatch_action(current, step.id, snapshot, opts) do
          :dispatch when cursor == current and version == locked.updated_at ->
            commit_visit(task, step, locked, prepared, opts)

          :dispatch ->
            Multi.error(Multi.new(), :execution, :stale_dispatch)

          action ->
            Multi.new() |> Multi.put(:action, action) |> Multi.put(:execution, current)
        end
      end)

    case Repo.transaction(multi) do
      {:ok, %{action: action, execution: execution}} -> {:ok, action, execution}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  defp commit_visit(task, step, locked, prepared, opts) do
    with {:ok, changeset} <- prepared,
         {:ok, current_task} <- validate_current_visit(task, step, opts),
         :ok <- validate_owner(current_task, locked),
         :ok <- Root.validate_dependencies(locked),
         {:ok, daemon} <-
           Placement.execution_daemon(
             current_task,
             Task.workspace_daemon(current_task),
             if(opts[:slot_id], do: :reserved, else: :admission),
             step
           ) do
      commit_dispatch(
        current_task,
        locked,
        put_source_revision(changeset, daemon, current_task),
        Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      )
    else
      # The run stays active. Recovery admits it again once the condition clears.
      {:error, reason} when reason in [:blocked, :resources_unknown, :insufficient_resources] ->
        Multi.error(Multi.new(), :execution, :stale_dispatch)

      {:error, {reason, _details}} when reason in @awaited_evidence ->
        Multi.error(Multi.new(), :execution, :stale_dispatch)

      {:error, reason} ->
        Multi.error(Multi.new(), :execution, reason)
    end
  end

  defp put_source_revision(changeset, daemon, task) do
    revision = ProjectLocations.ready_revision(daemon, task.project_id)
    Ecto.Changeset.put_change(changeset, :source_revision, revision)
  end

  defp cursor(run, lock \\ nil)
  defp cursor(%{latest_step_execution_id: nil}, _lock), do: {:ok, nil}

  defp cursor(%{latest_step_execution_id: id}, lock) do
    query = from e in StepExecution, where: e.id == ^id
    query = if lock, do: from(e in query, lock: "FOR UPDATE"), else: query

    case Repo.one(query) do
      nil -> {:error, :stale_dispatch}
      current -> {:ok, current}
    end
  end

  defp validate_current_visit(task, step, opts) do
    current = Repo.one(from t in Task, where: t.id == ^task.id, lock: "FOR UPDATE")

    if current && (!opts[:reuse_active] || current.current_step_id == step.id),
      do: {:ok, current},
      else: {:error, :stale_dispatch}
  end

  defp validate_owner(_, %TaskRun{actual_daemon_id: nil}), do: :ok

  defp validate_owner(task, run) do
    case Task.workspace_daemon(task) do
      nil -> {:error, :workspace_required}
      id when id == run.actual_daemon_id -> :ok
      _ -> {:error, :workspace_locked}
    end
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

      not TaskRunStatus.stoppable?(task_run.status) ->
        {:error, {:task_run_not_dispatchable, task_run.status}}

      true ->
        Lookup.validate_task(task_run, task)
    end
  end

  # The execution id is allocated up front because a new or forked
  # conversation is rooted at the execution itself. A retry is recognised from
  # the persisted cursor rather than FSM state so a restart retries the same
  # way.
  defp prepare_execution(task, step, task_run, handoff, opts, cursor) do
    execution_id = Keyword.get_lazy(opts, :execution_id, &Ecto.UUID.generate/0)
    failed = failed_attempt(cursor, step.id)
    handoff = if failed, do: failed.handoff, else: handoff

    with {:ok, config} <- render_config(task, step, task_run, handoff),
         {:ok, session} <- entry_session(task_run, step, failed, opts[:session], execution_id) do
      changeset =
        task
        |> execution_struct(step, task_run, handoff)
        |> StepExecution.create_changeset(model_attrs(config))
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
    execution = execution_struct(task, step, task_run, handoff)
    execution_data = ExecutionHistory.build_execution_data(task, execution, task_run)
    context = PromptContext.build_context(task, execution_data, step, task_run)

    with {:error, reason} <- ExecutionConfig.render(step, context) do
      {:error, {:config_render_failed, reason}}
    end
  end

  defp commit_dispatch(task, task_run, changeset, now) do
    Multi.new()
    |> Multi.put(:action, :dispatch)
    |> Multi.insert(:execution, changeset)
    |> Multi.update(:run, fn %{execution: execution} ->
      TaskRun.update_changeset(task_run, %{
        status: :executing,
        latest_step_execution_id: execution.id
      })
    end)
    |> Multi.update(:task, task_dispatch_changeset(task, now))
  end

  @doc "Delivers a committed attempt. A failed_run result has already been persisted atomically."
  @spec deliver(action(), Task.t(), WorkflowStep.t(), StepExecution.t(), TaskRun.t()) ::
          {:ok, StepExecution.t()} | {:failed_run, term()} | {:error, term()}
  def deliver(:ok, _task, _step, execution, _run), do: {:ok, execution}

  def deliver(_action, _task, _step, %{status: status} = execution, _run)
      when status != "started",
      do: {:ok, execution}

  def deliver(action, task, step, execution, run) when action in [:dispatch, :replay] do
    case broadcast_dispatch(task, step, execution, run) do
      # Nothing was sent. The attempt stays started and recovery replays it.
      {:error, {reason, _details}} when reason in @awaited_evidence -> {:error, :stale_dispatch}
      {:error, reason} -> fail_delivery(run.id, execution.id, reason)
      delivered -> delivered
    end
  end

  # A competing dispatcher may have delivered the same execution successfully.
  # Only the still-started current cursor may be failed by this broadcast.
  defp fail_delivery(run_id, execution_id, reason) do
    multi =
      Multi.new()
      |> Multi.run(:run, fn _, _ -> Lookup.fetch_locked(run_id) end)
      |> Multi.merge(fn %{run: run} ->
        case {TaskRunStatus.stoppable?(run.status), cursor(run, :locked)} do
          {true, {:ok, %{id: ^execution_id, status: "started"} = execution}} ->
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
        {:failed_run, reason}

      {:error, _, error, _} ->
        {:error, error}
    end
  end

  defp model_attrs(%Config.StructuredInference{provider: provider, model: model}),
    do: %{model: model, model_provider: provider}

  defp model_attrs(_config), do: %{}

  defp execution_struct(task, step, task_run, handoff) do
    %StepExecution{
      user_id: task.user_id,
      project_id: task.project_id,
      task_id: task.id,
      task_run_id: task_run.id,
      workflow_id: task.workflow_id,
      step_id: step.id,
      step_name: step.name,
      step_type: step.step_type,
      harness: step.harness,
      status: "started",
      handoff: handoff
    }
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

    command = %{execution: execution, step: step, task: task}
    daemon_id = Task.workspace_daemon(task)

    with :ok <- validate_owner(task, task_run),
         {:ok, _} <- Placement.delivery_daemon(command, daemon_id),
         :ok <- CommandBroadcaster.broadcast_run_step(command, daemon_id) do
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
