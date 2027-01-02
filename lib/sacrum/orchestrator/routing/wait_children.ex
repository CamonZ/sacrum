defmodule Sacrum.Orchestrator.Routing.WaitChildren do
  @moduledoc """
  Enters a wait_children step and reconciles direct child runs in one transaction.
  A parked parent releases its slot and dispatches unblocked children after commit.
  """

  import Ecto.Query
  require Logger

  alias Ecto.Multi
  alias Sacrum.Orchestrator.{EntrySession, FSMData, Scheduler, WorkflowGraph}
  alias Sacrum.Orchestrator.Routing.WaitChildren.{ChildRuns, Snapshot}
  alias Sacrum.Orchestrator.TaskRuns.{Admission, Lookup, StateTransitions}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun}
  alias Sacrum.Repo.{TaskDependencies, TaskHierarchy}
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus
  alias Sacrum.Tasks.Status

  @dialyzer {:no_opaque, commit_entry: 3, park_and_reconcile: 6, queue_ready_parent: 1}

  @type effect :: {:schedule_children, [{Task.t(), TaskRun.t()}]}
  @spec handle_wait_children_entry(FSMData.t()) ::
          {:advance_parent | :stop_parent | :retry_entry | :stale_cursor | {:error, term()},
           FSMData.t(), [effect()]}
  def handle_wait_children_entry(data) do
    with {:ok, step} <- WorkflowGraph.get_current_step(data),
         {:ok, cursor} <-
           Lookup.fetch_for_task(data.user_id, data.project_id, data.task.id, data.task_run_id),
         {:ok, changes} <- commit_entry(data, step, cursor) do
      updated = %{
        data
        | task_run: changes.run,
          current_execution_id: changes.execution.id,
          current_execution: changes.execution
      }

      case changes do
        %{schedulable: children} ->
          {:stop_parent, updated, [{:schedule_children, children}]}

        _ ->
          {:advance_parent, updated, []}
      end
    else
      {:error, :child_run_busy} ->
        {:retry_entry, data, []}

      {:error, :stale_cursor} ->
        {:stale_cursor, data, []}

      {:error, reason} ->
        Logger.error("[WaitChildren] Entry failed for task #{data.task.id}: #{inspect(reason)}")
        {{:error, reason}, data, []}
    end
  end

  @doc "Validates an outgoing wait against the caller's locked run before touching the execution."
  @spec prepare_advance(Multi.t(), FSMData.t(), TaskRun.t(), tuple()) :: Multi.t()
  def prepare_advance(multi, data, run, decision) do
    cond do
      not current_wait?(data, run) ->
        Multi.error(multi, :wait_cursor, :stale_cursor)

      run.status == :waiting and decision == {:next_state, :awaiting_execution} ->
        Multi.update(
          multi,
          :task_run,
          StateTransitions.queued_changeset(run, data.current_execution_id)
        )

      true ->
        multi
    end
  end

  defp current_wait?(%{current_execution_id: id}, %TaskRun{
         latest_step_execution_id: id,
         status: status
       })
       when is_binary(id) and status in [:queued, :waiting, :executing], do: true

  # A fresh run can resume the waiting execution from a prior failed advance.
  defp current_wait?(%{current_execution: %StepExecution{task_run_id: previous}}, %TaskRun{
         id: id,
         latest_step_execution_id: nil,
         status: status
       })
       when previous != id and status in [:queued, :executing], do: true

  defp current_wait?(_data, _run), do: false

  defp commit_entry(data, step, cursor) do
    Multi.new()
    |> Multi.run(:locked, fn _, _ -> lock_fresh_entry(cursor, step.id) end)
    |> Multi.run(:loaded, fn repo, _ ->
      # Read completion state from the rows returned after acquiring the locks.
      children =
        repo.all(
          from t in Task,
            where: t.parent_id == ^data.task.id and is_nil(t.completed_at),
            order_by: t.id,
            lock: "FOR UPDATE"
        )

      {:ok,
       load_snapshot(
         Enum.sort_by(children, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})
       )}
    end)
    |> Multi.merge(fn %{locked: run, loaded: loaded} ->
      id = Ecto.UUID.generate()
      writes = Multi.insert(Multi.new(), :execution, waiting_execution(data, step, loaded, id))

      if loaded.direct_children == [] do
        Multi.update(writes, :run, StateTransitions.queued_changeset(run, id))
      else
        park_and_reconcile(writes, data, step, loaded, run, id)
      end
    end)
    |> Repo.transaction()
    |> case do
      {:ok, changes} -> {:ok, changes}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  defp lock_fresh_entry(cursor, step_id) do
    with {:ok, run} <- Lookup.lock_entry_cursor(cursor) do
      cond do
        run.status not in [:queued, :executing] ->
          {:error, :stale_cursor}

        is_nil(run.latest_step_execution_id) ->
          {:ok, run}

        Repo.exists?(
          from e in StepExecution,
            where:
              e.id == ^run.latest_step_execution_id and
                e.step_id == ^step_id and e.status == "waiting"
        ) ->
          {:error, :stale_cursor}

        true ->
          {:ok, run}
      end
    end
  end

  defp waiting_execution(data, step, loaded, id) do
    %StepExecution{id: id, user_id: data.user_id, project_id: data.project_id}
    |> StepExecution.create_changeset(%{
      task_id: data.task.id,
      task_run_id: data.task_run_id,
      workflow_id: data.task.workflow_id,
      step_id: step.id,
      step_name: step.name,
      step_type: step.step_type,
      status: "waiting",
      handoff: %{"child_ids" => Enum.map(loaded.direct_children, & &1.id)},
      output: Jason.encode!(Snapshot.build(data.task, loaded))
    })
    |> StepExecution.put_config(step.config)
  end

  defp park_and_reconcile(writes, data, step, loaded, run, trigger_id) do
    children = loaded.direct_children

    session =
      case step.config do
        %{session: session} -> session
        _ -> nil
      end

    with :ok <- ensure_workflows(children),
         {:ok, entry_session} <- EntrySession.child(session, run),
         {:ok, active_runs} <- lock_active_runs(children),
         {:ok, plan} <-
           ChildRuns.plan_reconciliation(children, active_runs, run, {trigger_id, entry_session}) do
      writes
      |> Multi.update(:run, StateTransitions.waiting_changeset(run, trigger_id))
      |> Multi.update(:task, Status.changeset(data.task))
      |> ChildRuns.append_plan(plan)
      |> Multi.run(:blocked, fn _, changes ->
        {:ok, record_blocked(children, loaded.blocked_ids, changes)}
      end)
      |> Multi.run(:schedulable, fn _, changes ->
        {:ok,
         for(
           child <- children,
           not MapSet.member?(loaded.blocked_ids, child.id),
           do: {child, Map.fetch!(changes, {:child_run, child.id})}
         )}
      end)
    else
      {:error, reason} -> Multi.error(Multi.new(), :reconciliation, reason)
    end
  end

  defp record_blocked(children, blocked_ids, changes) do
    blockers =
      children
      |> Enum.map(& &1.id)
      |> Enum.filter(&MapSet.member?(blocked_ids, &1))
      |> TaskDependencies.incomplete_direct_blockers()

    for {child_id, blocker_ids} <- blockers,
        %{latest_step_execution_id: nil} = run <- [Map.fetch!(changes, {:child_run, child_id})],
        do: Admission.record(run, {:blocked, blocker_ids})
  end

  # Completion can already own a child run while waiting for its task. Release the
  # entire entry transaction on contention, so completion can commit before retry.
  defp lock_active_runs([]), do: {:ok, []}

  defp lock_active_runs(children) do
    ids = Enum.map(children, & &1.id)

    active =
      from r in TaskRun, where: r.task_id in ^ids and r.status in ^TaskRunStatus.active_statuses()

    expected = Repo.all(select(active, [r], r.id))
    locked = Repo.all(from r in active, order_by: r.id, lock: "FOR UPDATE SKIP LOCKED")
    if length(expected) == length(locked), do: {:ok, locked}, else: {:error, :child_run_busy}
  end

  defp ensure_workflows(children) do
    if Enum.all?(children, & &1.workflow_id), do: :ok, else: {:error, :child_missing_workflow}
  end

  @doc "Dispatches each child independently after its run commits. Queued runs remain recoverable."
  @spec schedule_children([{Task.t(), TaskRun.t()}]) :: :ok
  def schedule_children(children) do
    Enum.each(children, fn {child, run} ->
      case schedule_child(child.id, run.id) do
        :ok ->
          :ok

        {:error, :orchestrator_already_running} ->
          :ok

        {:error, reason} ->
          Logger.error("[WaitChildren] Failed to schedule child #{child.id}: #{inspect(reason)}")
      end
    end)
  end

  # A scheduler restart or call timeout must not interrupt the remaining dispatches.
  defp schedule_child(task_id, run_id) do
    Scheduler.schedule_task_run(task_id, run_id)
  catch
    :exit, reason -> {:error, reason}
  end

  @spec should_wake_parent(Task.t()) :: :wake | :no_wake | {:error, term()}
  def should_wake_parent(task) do
    case Repo.one(waiting_query(task.id)) do
      nil -> :no_wake
      execution -> wake_decision(execution)
    end
  end

  @doc "Queues a satisfied wait cursor durably, including when its old orchestrator is still exiting."
  @spec queue_ready_parent(Task.t()) :: {:ok, TaskRun.t() | nil} | {:error, term()}
  def queue_ready_parent(task) do
    Multi.new()
    |> Multi.run(:execution, fn _, _ ->
      query =
        from [e, r] in waiting_query(task.id),
          preload: [task_run: r],
          lock: fragment("FOR UPDATE OF ?", r)

      {:ok, Repo.one(query)}
    end)
    |> Multi.run(:run, fn repo, %{execution: execution} ->
      case execution && wake_decision(execution) do
        :wake -> repo.update(StateTransitions.queued_changeset(execution.task_run, execution.id))
        {:error, reason} -> {:error, reason}
        _ -> {:ok, nil}
      end
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{run: run}} -> {:ok, run}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  defp wake_decision(execution) do
    with {:ok, ids} when is_list(ids) <- Map.fetch(execution.handoff || %{}, "child_ids"),
         {:ok, children} <- fetch_children(ids) do
      if Enum.all?(children, &(not is_nil(&1.completed_at))), do: :wake, else: :no_wake
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_child_ids}
    end
  end

  @doc "Resolves re-entry against the current wait cursor or an eligible failed transition."
  @spec resume_reason(FSMData.t()) ::
          {:wait_children, StepExecution.t()} | :children_pending | :fresh
  def resume_reason(
        %{
          current_execution:
            %StepExecution{step_type: :wait_children, status: "waiting"} = execution
        } = data
      ) do
    if match?(%TaskRun{status: :waiting}, data.task_run) and
         should_wake_parent(data.task) != :wake,
       do: :children_pending,
       else: {:wait_children, execution}
  end

  def resume_reason(data) do
    case failed_transition_retry(data.task, data.task_run) do
      nil -> :fresh
      execution -> {:wait_children, execution}
    end
  end

  # A fresh run may retry a failed outgoing transition using the execution
  # whose artifact validation failed. A historical wait on any other run is inert.
  @spec failed_transition_retry(Task.t(), TaskRun.t() | nil) :: StepExecution.t() | nil
  defp failed_transition_retry(task, %TaskRun{latest_step_execution_id: nil} = run) do
    previous =
      from r in TaskRun,
        where: r.task_id == ^task.id and r.id != ^run.id,
        order_by: [desc: r.inserted_at, desc: r.id],
        limit: 1

    with %TaskRun{status: :failed, latest_step_execution_id: id} = failed when is_binary(id) <-
           Repo.one(previous),
         %StepExecution{} = execution <-
           Repo.get_by(StepExecution,
             id: id,
             task_run_id: failed.id,
             step_id: task.current_step_id,
             step_type: :wait_children,
             status: "waiting"
           ),
         :wake <- wake_decision(execution) do
      execution
    else
      _ -> nil
    end
  end

  defp failed_transition_retry(_task, _run), do: nil

  defp waiting_query(task_id) do
    active_waiting()
    |> where([e], e.task_id == ^task_id and e.step_type == :wait_children)
    |> order_by([e], desc: e.inserted_at, desc: e.id)
    |> limit(1)
  end

  defp active_waiting do
    from e in StepExecution,
      join: r in TaskRun,
      on: r.id == e.task_run_id and r.task_id == e.task_id and r.latest_step_execution_id == e.id,
      where: r.status == :waiting and e.status == "waiting"
  end

  defp fetch_children(ids) do
    ids = Enum.uniq(ids)

    if Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))) do
      children = Repo.all(from t in Task, where: t.id in ^ids)
      if length(children) == length(ids), do: {:ok, children}, else: {:error, :child_not_found}
    else
      {:error, :invalid_child_ids}
    end
  end

  @spec snapshot_output(Task.t(), [Task.t()]) :: String.t()
  def snapshot_output(parent, direct_children) do
    parent |> Snapshot.build(load_snapshot(direct_children)) |> Jason.encode!()
  end

  defp load_snapshot(direct) do
    ids = Enum.map(direct, & &1.id)

    descendants =
      Task
      |> where([t], t.id in ^ids)
      |> TaskHierarchy.descendants_query()
      |> where([t], t.id in ^ids or is_nil(t.completed_at))
      |> Repo.all()

    tasks =
      (direct ++ descendants) |> Enum.uniq_by(& &1.id) |> Repo.preload([:workflow, :current_step])

    by_id = Map.new(tasks, &{&1.id, &1})
    ids = Map.keys(by_id)

    %{
      direct_children: Enum.map(direct, &Map.fetch!(by_id, &1.id)),
      descendants: Enum.map(descendants, &Map.fetch!(by_id, &1.id)),
      blocked_ids: MapSet.new(TaskDependencies.incomplete_direct_blocker_task_ids(ids)),
      parked_ids: parked_ids(for task <- tasks, is_nil(task.completed_at), do: task.id)
    }
  end

  defp parked_ids([]), do: MapSet.new()

  defp parked_ids(ids) do
    active_waiting()
    |> where([e], e.task_id in ^ids)
    |> select([e], e.task_id)
    |> Repo.all()
    |> MapSet.new()
  end
end
