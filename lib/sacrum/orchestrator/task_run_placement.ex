defmodule Sacrum.Orchestrator.TaskRunPlacement do
  @moduledoc """
  Resolves the daemon placement for a task-run tree.

  Legacy trees share the root daemon. In distributed trees a ticket under an
  epic owns its workspace. Other children inherit the admitted parent's owner.
  Both policies share one concurrency group across the entire tree.
  """

  import Ecto.Query

  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Daemon, StepExecution, Task, TaskRun}
  alias Sacrum.Tasks.Placement

  @doc """
  Resolves placement once for a task-run admission attempt.

  The task row is refreshed before placement so direct dispatch sees a workspace
  assigned immediately before the process started. Root lookup, conflict
  validation, child assignment, and daemon limit lookup are kept in this one
  placement pass.
  """
  @spec resolve_admission_options(Task.t(), TaskRun.t()) ::
          {:ok, Task.t(), keyword()} | {:error, atom() | tuple()}
  def resolve_admission_options(%Task{} = task, %TaskRun{} = task_run) do
    case Repo.transact(fn -> place(task, task_run) end) do
      {:ok, {placed_task, options}} -> {:ok, placed_task, options}
      {:error, reason} -> {:error, reason}
    end
  end

  defp place(
         %Task{id: task_id, user_id: user_id, project_id: project_id} = task,
         %TaskRun{task_id: task_id, user_id: user_id, project_id: project_id} = task_run
       ) do
    with {:ok, root_run} <- root_run(task_run),
         {:ok, root_task, task} <- lock_placement_tasks(task, root_run.task_id),
         {:ok, daemon} <- owner(root_run, root_task, task_run, task),
         {:ok, placed_task} <- place_on_daemon(task, daemon.id),
         :ok <- record_location(task_run, daemon),
         :ok <- clear_diagnosis(task_run) do
      options = [daemon_id: daemon.id, daemon_max_concurrency: daemon.max_concurrency]
      {:ok, {placed_task, options ++ concurrency_scope(root_run)}}
    end
  end

  defp place(_task, _task_run), do: {:error, :root_task_run_not_found}

  defp owner(root_run, root_task, task_run, task) do
    case expected_owner(root_run, root_task, task_run, task) do
      {:ok, :any} -> Placement.select_connected_daemon(task)
      {:ok, daemon_id} -> Placement.execution_daemon(task, daemon_id)
      {:error, _} = error -> error
    end
  end

  # Once admitted, recovery must not reselect based on mutable task levels or fleet load.
  defp expected_owner(%{distributed_tickets: true}, _, %{actual_daemon_id: id}, _)
       when is_binary(id),
       do: {:ok, id}

  defp expected_owner(
         %{distributed_tickets: true} = root,
         _,
         %{parent_task_run_id: parent_id},
         task
       )
       when is_binary(parent_id) do
    parent =
      from r in TaskRun,
        join: t in Task,
        on: t.id == r.task_id,
        where:
          r.id == ^parent_id and coalesce(r.root_task_run_id, r.id) == type(^root.id, :binary_id),
        where: r.user_id == ^task.user_id and r.project_id == ^task.project_id,
        where: t.user_id == r.user_id and t.project_id == r.project_id,
        select: {t.level, r.actual_daemon_id}

    case Repo.one(parent) do
      nil ->
        {:error, :root_task_run_not_found}

      {level, daemon_id} ->
        if Task.independent_ticket?(level, task.level),
          do: {:ok, Task.workspace_daemon(task) || :any},
          else: {:ok, daemon_id}
    end
  end

  defp expected_owner(_, root_task, _, _), do: {:ok, Task.workspace_daemon(root_task)}

  @observed_fields ~w(
    assigned_daemon_id assigned_location_id expected_daemon_id expected_location_id
    expected_daemon_status pinned_location_id
  )a

  @type observation :: %{optional(atom()) => String.t() | nil}

  @doc "The assignments that `observe/1` reads."
  @spec observed_fields() :: [atom()]
  def observed_fields, do: @observed_fields

  @doc """
  Reads the assignments that decide a run's owner, without locks or writes.

  Two equal observations give the same owner conflict. Health, checkout reports
  and capacity are not included. An unresolvable tree has only nil values.
  """
  @spec observe(TaskRun.t()) :: observation()
  def observe(%TaskRun{} = run) do
    with {:ok, root_run} <- root_run(run),
         %Task{} = task <- Repo.get(Task, run.task_id),
         %Task{} = root_task <- Repo.get(Task, root_run.task_id),
         {:ok, expected} <- expected_owner(root_run, root_task, run, task) do
      observation(task, expected)
    else
      _ -> Map.from_keys(@observed_fields, nil)
    end
  end

  defp observation(task, expected) do
    assigned_id = Task.workspace_daemon(task)
    expected_id = if expected != :any, do: expected
    ids = Enum.reject([assigned_id, expected_id], &is_nil/1)

    daemons =
      Map.new(
        Repo.all(from d in Daemon, where: d.id in ^ids and d.user_id == ^task.user_id),
        &{&1.id, &1}
      )

    assigned = daemons[assigned_id]
    owner = daemons[expected_id]

    %{
      assigned_daemon_id: assigned_id,
      assigned_location_id: assigned && assigned.location_id,
      expected_daemon_id: expected_id,
      expected_location_id:
        if(expected == :any, do: task.pinned_location_id, else: owner && owner.location_id),
      expected_daemon_status: owner && owner.status,
      pinned_location_id: task.pinned_location_id
    }
  end

  defp clear_diagnosis(run) do
    diagnosed = from r in TaskRun, where: r.id == ^run.id and not is_nil(r.admission_diagnosis)
    Repo.update_all(diagnosed, set: [admission_diagnosis: nil, updated_at: DateTime.utc_now()])
    :ok
  end

  defp record_location(%TaskRun{actual_daemon_id: id}, %Daemon{id: id}), do: :ok

  defp record_location(run, daemon) do
    query =
      from r in TaskRun,
        where: r.id == ^run.id and r.task_id == ^run.task_id and r.user_id == ^daemon.user_id

    case Repo.update_all(where(query, [r], is_nil(r.actual_daemon_id)),
           set: [actual_daemon_id: daemon.id, actual_location_id: daemon.location_id]
         ) do
      {1, _} ->
        :ok

      {0, _} ->
        if Repo.exists?(where(query, [r], r.actual_daemon_id == ^daemon.id)),
          do: :ok,
          else: {:error, :workspace_locked}
    end
  end

  defp root_run(%TaskRun{root_task_run_id: nil} = run), do: {:ok, run}

  defp root_run(run) do
    case Repo.get_by(TaskRun,
           id: run.root_task_run_id,
           user_id: run.user_id,
           project_id: run.project_id
         ) do
      nil -> {:error, :root_task_run_not_found}
      root -> {:ok, root}
    end
  end

  # Acquiring the root lock first matches parent-to-child writes. For root
  # admission one write lock also avoids a shared-to-exclusive lock upgrade.
  defp lock_placement_tasks(%Task{id: id} = task, id) do
    with {:ok, fresh} <- refresh_task(task), do: {:ok, fresh, fresh}
  end

  defp lock_placement_tasks(task, root_id) do
    with {:ok, root} <- fetch_task_by_id(root_id, task.user_id, task.project_id),
         {:ok, fresh} <- refresh_task(task) do
      {:ok, root, fresh}
    end
  end

  # Explicit nil disables the pool's first-daemon binding without losing the root limit.
  defp concurrency_scope(%TaskRun{distributed_tickets: true, id: id, max_concurrency: limit}),
    do: [task_group_id: nil, root_task_run_id: id, max_concurrency: limit]

  defp concurrency_scope(%TaskRun{id: id, max_concurrency: limit})
       when is_integer(limit) and limit > 0,
       do: [task_group_id: id, root_task_run_id: id, max_concurrency: limit]

  defp concurrency_scope(%TaskRun{id: id}), do: [task_group_id: id]

  @doc "Uses recorded ownership, falling back to root affinity only for legacy trees."
  @spec daemon_id_for_execution(StepExecution.t()) ::
          {:ok, binary()} | {:error, atom()}
  def daemon_id_for_execution(%StepExecution{task_run_id: nil} = execution) do
    query =
      from task in Task,
        where:
          task.id == ^execution.task_id and task.user_id == ^execution.user_id and
            task.project_id == ^execution.project_id,
        select: task.workspace_daemon_id

    daemon_result(Repo.one(query))
  end

  def daemon_id_for_execution(%StepExecution{} = execution) do
    query =
      from run in TaskRun,
        join: root_run in TaskRun,
        on: root_run.id == coalesce(run.root_task_run_id, run.id),
        join: root_task in Task,
        on: root_task.id == root_run.task_id,
        where: [
          id: ^execution.task_run_id,
          task_id: ^execution.task_id,
          user_id: ^execution.user_id,
          project_id: ^execution.project_id
        ],
        where:
          root_run.user_id == ^execution.user_id and
            root_run.project_id == ^execution.project_id and
            root_task.user_id == ^execution.user_id and
            root_task.project_id == ^execution.project_id,
        select:
          {run.actual_daemon_id, root_run.distributed_tickets, root_task.workspace_daemon_id}

    daemon_result(Repo.one(query))
  end

  defp daemon_result({nil, false, root}), do: daemon_result(root)
  defp daemon_result({actual, _, _}), do: daemon_result(actual)
  defp daemon_result(nil), do: {:error, :workspace_required}
  defp daemon_result(daemon_id), do: {:ok, daemon_id}

  defp refresh_task(task) do
    query =
      from t in Task,
        where:
          t.id == ^task.id and t.user_id == ^task.user_id and t.project_id == ^task.project_id,
        lock: "FOR UPDATE"

    case Repo.one(query) do
      %Task{} = fresh -> {:ok, Task.with_legacy_worktree(fresh)}
      nil -> {:error, :task_not_found}
    end
  end

  defp place_on_daemon(task, owner_id) do
    case Task.workspace_daemon(task) do
      ^owner_id -> {:ok, task}
      nil -> assign_daemon(task, owner_id)
      child_daemon -> {:error, {:child_daemon_conflict, child_daemon, owner_id}}
    end
  end

  defp assign_daemon(task, daemon_id) do
    workspace = %{daemon_id: daemon_id, worktree_path: Task.workspace_worktree(task)}

    case Repo.update(Task.update_changeset(task, %{workspace: workspace})) do
      {:ok, updated} -> {:ok, Task.with_legacy_worktree(updated)}
      {:error, changeset} -> {:error, {:child_placement_rejected, changeset}}
    end
  end

  defp fetch_task_by_id(task_id, user_id, project_id) do
    query =
      from t in Task,
        where: t.id == ^task_id and t.user_id == ^user_id and t.project_id == ^project_id,
        lock: "FOR SHARE"

    case Repo.one(query) do
      %Task{} = task -> {:ok, Task.with_legacy_worktree(task)}
      nil -> {:error, :root_task_not_found}
    end
  end
end
