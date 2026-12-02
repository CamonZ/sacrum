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
  alias Sacrum.Orchestrator.TaskRuns.{Lookup, StateTransitions}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun}
  alias Sacrum.Repo.{TaskDependencies, TaskHierarchy}
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus
  alias Sacrum.Tasks.Status

  @dialyzer {:no_opaque, commit_entry: 3, park_and_reconcile: 6, queue_ready_parent: 1}

  @type effect :: {:release_slot, term()} | {:schedule_children, [{Task.t(), TaskRun.t()}]}
  @spec handle_wait_children_entry(FSMData.t()) ::
          {:advance_parent | :stop_parent | :retry_entry | :stale_cursor | :error_parent,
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
          {:stop_parent, %{updated | slot_id: nil},
           release_slot(data, [{:schedule_children, children}])}

        _ ->
          {:advance_parent, updated, []}
      end
    else
      {:error, :child_run_busy} ->
        {:retry_entry, data, []}

      {:error, :stale_cursor} ->
        {:stale_cursor, %{data | slot_id: nil}, release_slot(data, [])}

      {:error, reason} ->
        Logger.error("[WaitChildren] Entry failed for task #{data.task.id}: #{inspect(reason)}")
        {:error_parent, %{data | slot_id: nil}, release_slot(data, [])}
    end
  end

  # Retry locally three times, then leave the durable cursor to scheduler recovery.
  @spec retry_entry(FSMData.t(), non_neg_integer()) ::
          {:keep_state, FSMData.t(), list()} | {:stop, :normal, FSMData.t()}
  def retry_entry(data, attempt) when attempt < 3 do
    {:keep_state, data,
     [{:state_timeout, 20 * Integer.pow(2, attempt), {:wait_children, attempt + 1}}]}
  end

  def retry_entry(data, _attempt) do
    Logger.warning(
      "[WaitChildren] Deferring contended run #{data.task_run_id} to scheduler recovery"
    )

    {:stop, :normal, data}
  end

  @spec prepare_advance(FSMData.t(), tuple()) :: {:ok, map()} | {:error, term()}
  def prepare_advance(data, {:next_state, :awaiting_execution}) do
    with {:ok, run} <- Lookup.fetch_locked(data.task_run_id),
         {:ok, ready} <- queue_for_advance(run, data.current_execution_id) do
      {:ok, %{task_run: ready}}
    end
  end

  def prepare_advance(_data, _decision), do: {:ok, %{}}

  defp queue_for_advance(%TaskRun{status: :waiting, latest_step_execution_id: id} = run, id),
    do: Repo.update(StateTransitions.queued_changeset(run, id))

  defp queue_for_advance(%TaskRun{status: status} = run, _) when status in [:queued, :executing],
    do: {:ok, run}

  defp queue_for_advance(_, _), do: {:error, :stale_cursor}

  defp release_slot(%{slot_id: nil}, effects), do: effects
  defp release_slot(%{slot_id: slot}, effects), do: [{:release_slot, slot} | effects]

  defp commit_entry(data, step, cursor) do
    Multi.new()
    |> Multi.run(:locked, fn _, _ -> lock_fresh_entry(cursor, step.id) end)
    |> Multi.run(:loaded, fn repo, _ ->
      # Read completion state from the rows returned after acquiring the locks.
      children =
        repo.all(
          from t in Task, where: t.parent_id == ^data.task.id, order_by: t.id, lock: "FOR UPDATE"
        )

      {:ok,
       load_snapshot(
         data.task,
         Enum.sort_by(children, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})
       )}
    end)
    |> Multi.merge(fn %{locked: run, loaded: loaded} ->
      id = Ecto.UUID.generate()
      writes = Multi.insert(Multi.new(), :execution, waiting_execution(data, step, loaded, id))

      if satisfied?(loaded.direct_children, loaded.parked_ids) do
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
    children = Enum.filter(loaded.direct_children, &is_nil(&1.completed_at))

    session =
      case step.config do
        %{session: session} -> session
        _ -> nil
      end

    with :ok <- ensure_workflows(loaded.direct_children),
         {:ok, entry_session} <- EntrySession.child(session, run),
         {:ok, active_runs} <- lock_active_runs(children),
         {:ok, plan} <-
           ChildRuns.plan_reconciliation(children, active_runs, run, {trigger_id, entry_session}) do
      writes
      |> Multi.update(:run, StateTransitions.waiting_changeset(run, trigger_id))
      |> Multi.update(:task, Status.changeset(data.task))
      |> ChildRuns.append_plan(plan)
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
      if satisfied?(children, parked_ids(ids)), do: :wake, else: :no_wake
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
         %StepExecution{handoff: %{"child_ids" => ids}} = execution when is_list(ids) <-
           Repo.get_by(StepExecution,
             id: id,
             task_run_id: failed.id,
             step_id: task.current_step_id,
             step_type: :wait_children,
             status: "waiting"
           ),
         children = TaskHierarchy.get_children(task),
         true <- MapSet.new(ids) == MapSet.new(children, & &1.id),
         true <- satisfied?(children, parked_ids(ids)) do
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

  defp satisfied?(children, parked) do
    Enum.all?(children, &(not is_nil(&1.completed_at) and not MapSet.member?(parked, &1.id)))
  end

  @spec snapshot_output(Task.t(), [Task.t()]) :: String.t()
  def snapshot_output(parent, direct_children) do
    parent |> Snapshot.build(load_snapshot(parent, direct_children)) |> Jason.encode!()
  end

  defp load_snapshot(parent, direct) do
    descendants = TaskHierarchy.get_descendants(parent)

    tasks =
      (direct ++ descendants) |> Enum.uniq_by(& &1.id) |> Repo.preload([:workflow, :current_step])

    by_id = Map.new(tasks, &{&1.id, &1})
    ids = Map.keys(by_id)

    %{
      direct_children: Enum.map(direct, &Map.fetch!(by_id, &1.id)),
      descendants: Enum.map(descendants, &Map.fetch!(by_id, &1.id)),
      blocked_ids: MapSet.new(TaskDependencies.incomplete_direct_blocker_task_ids(ids)),
      parked_ids: parked_ids(ids)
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
