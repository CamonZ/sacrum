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

  alias Sacrum.Accounts.StepExecutions

  alias Sacrum.Orchestrator.{ExecutionConfig, ExecutionHistory, PromptContext, SessionBinding}

  alias Sacrum.Orchestrator.TaskRuns.Failure
  alias Sacrum.Realtime.CommandBroadcaster
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun, WorkflowStep}
  alias Sacrum.Repo.Schemas.WorkflowStep.Config
  alias Sacrum.Routing.RouteMode
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus
  alias Sacrum.Tasks.Status

  @typep handoff :: map() | nil
  # The new execution's id with its resolved conversation fields.
  @typep session :: %{
           required(:id) => Ecto.UUID.t(),
           required(:resume_session_id) => String.t() | nil,
           required(:conversation_root_execution_id) => Ecto.UUID.t() | nil,
           required(:forked_from_execution_id) => Ecto.UUID.t() | nil
         }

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
    with :ok <- validate_dispatch_context(task, step, task_run),
         :ok <- validate_dispatchable_step(step),
         :ok <- validate_workflow(task),
         {:ok, result} <-
           Repo.transaction(fn -> reserve_execution(task, step, task_run, handoff, opts) end) do
      case result do
        {:dispatch, execution} -> deliver(task, step, execution, task_run)
        {:replay, execution} -> broadcast_dispatch(task, step, execution, task_run)
        other -> other
      end
    else
      {:error, reason} = err ->
        Logger.error("[ExecutionDispatcher] create_and_dispatch failed: #{inspect(reason)}")
        mark_dispatch_failure(task_run.id, reason)
        err
    end
  end

  # Normal orchestration reconciles under the same row lock as cursor stamping.
  # Explicit dispatch callers may request a new visit to the same step.
  defp reserve_execution(task, step, snapshot, handoff, opts) do
    run = Repo.one!(from r in TaskRun, where: r.id == ^snapshot.id, lock: "FOR UPDATE")

    case validate_task_run(run, task) do
      {:error, reason} -> Repo.rollback(reason)
      {:ok, _run} -> :ok
    end

    cursor =
      run.latest_step_execution_id && Repo.get(StepExecution, run.latest_step_execution_id)

    case dispatch_action(cursor, step.id, snapshot, opts) do
      :dispatch ->
        with :ok <- validate_current_visit(task, step, opts) do
          dispatch_new_execution(task, step, run, handoff, opts[:session], cursor)
        end

      action ->
        {action, cursor}
    end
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
      task.user_id != step.user_id -> {:error, :step_user_mismatch}
      task.user_id != task_run.user_id -> {:error, :task_run_user_mismatch}
      task.project_id != task_run.project_id -> {:error, :task_run_project_mismatch}
      task.id != task_run.task_id -> {:error, :task_run_task_mismatch}
      true -> :ok
    end
  end

  # The execution id is allocated up front because a new or forked
  # conversation is rooted at the execution itself. A retry is recognised from
  # the persisted cursor rather than FSM state so a restart retries the same
  # way.
  defp dispatch_new_execution(task, step, task_run, handoff, directive, cursor) do
    execution_id = Ecto.UUID.generate()
    failed = failed_attempt(cursor, step.id)
    handoff = if failed, do: failed.handoff, else: handoff

    with {:ok, config} <- render_config(task, step, task_run, handoff),
         {:ok, session} <- entry_session(task_run, step, failed, directive, execution_id) do
      commit_dispatch(
        task,
        step,
        task_run,
        handoff,
        config,
        Map.put(session, :id, execution_id)
      )
    end
  end

  defp failed_attempt(%StepExecution{step_id: id, status: "failed"} = execution, id),
    do: execution

  defp failed_attempt(_, _), do: nil

  defp entry_session(_task_run, step, %StepExecution{} = failed, _directive, execution_id),
    do: {:ok, SessionBinding.retry(step, failed, execution_id)}

  defp entry_session(task_run, step, nil, directive, execution_id),
    do: resolve_session(task_run, step, directive, execution_id)

  # A conversation that cannot be resumed or forked fails the dispatch rather
  # than silently starting another one.
  @spec resolve_session(TaskRun.t(), WorkflowStep.t(), map() | nil, Ecto.UUID.t()) ::
          {:ok, SessionBinding.resolution()} | {:error, term()}
  defp resolve_session(task_run, step, directive, execution_id) do
    with {:error, reason} <- SessionBinding.resolve(task_run, step, directive, execution_id) do
      Logger.error("[ExecutionDispatcher] create_and_dispatch failed: #{inspect(reason)}")
      mark_dispatch_failure(task_run, reason)
      {:error, reason}
    end
  end

  # Renders the step's config with the execution context; a template that
  # cannot be rendered fails the dispatch before any execution row exists.
  @spec render_config(Task.t(), WorkflowStep.t(), TaskRun.t(), handoff()) ::
          {:ok, Config.t()} | {:error, term()}
  defp render_config(task, step, task_run, handoff) do
    execution = execution_struct(task, step, task_run, handoff, %{})
    execution_data = ExecutionHistory.build_execution_data(task, execution, task_run)
    context = PromptContext.build_context(task, execution_data, step, task_run)

    with {:error, reason} <- ExecutionConfig.render(step, context) do
      Logger.error("[ExecutionDispatcher] create_and_dispatch failed: #{inspect(reason)}")
      mark_dispatch_failure(task_run, {:config_render_failed, reason})
      {:error, {:config_render_failed, reason}}
    end
  end

  @spec commit_dispatch(
          Task.t(),
          WorkflowStep.t(),
          TaskRun.t(),
          handoff(),
          Config.t(),
          session()
        ) ::
          {:dispatch, StepExecution.t()} | {:error, term()}
  defp commit_dispatch(task, step, task_run, handoff, config, session) do
    changeset =
      task
      |> execution_changeset(step, task_run, handoff, model_attrs(config))
      |> StepExecution.put_config(config)
      |> StepExecution.put_session(session)

    with {:ok, execution} <- Repo.insert(changeset),
         {:ok, _run} <-
           task_run
           |> TaskRun.update_changeset(%{
             status: :executing,
             latest_step_execution_id: execution.id
           })
           |> Repo.update(),
         {:ok, _task} <- task |> task_dispatch_changeset() |> Repo.update() do
      {:dispatch, execution}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp deliver(task, step, execution, task_run) do
    with {:error, reason} <- broadcast_dispatch(task, step, execution, task_run) do
      StepExecutions.update(execution, %{
        status: "failed",
        output: "dispatch failed: #{inspect(reason)}"
      })

      mark_dispatch_failure(task_run, reason)
      {:error, reason}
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

  @spec task_dispatch_changeset(Task.t()) :: Ecto.Changeset.t()
  defp task_dispatch_changeset(task) do
    changes = if is_nil(task.started_at), do: %{started_at: DateTime.utc_now()}, else: %{}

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

  @spec validate_task_run(TaskRun.t(), Task.t()) :: {:ok, TaskRun.t()} | {:error, term()}
  defp validate_task_run(%TaskRun{} = task_run, task) do
    cond do
      task_run.user_id != task.user_id ->
        {:error, :task_run_user_mismatch}

      task_run.project_id != task.project_id ->
        {:error, :task_run_project_mismatch}

      task_run.task_id != task.id ->
        {:error, :task_run_task_mismatch}

      not TaskRunStatus.stoppable?(task_run.status) ->
        {:error, {:task_run_not_dispatchable, task_run.status}}

      true ->
        {:ok, task_run}
    end
  end

  @spec mark_dispatch_failure(term(), term()) ::
          :ok | {:ok, TaskRun.t() | :unchanged} | {:error, term()}
  defp mark_dispatch_failure(_task_run, reason)
       when reason in [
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
