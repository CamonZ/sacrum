defmodule Sacrum.Orchestrator.TaskRuns.Root do
  @moduledoc """
  Root TaskRun acquisition and dispatchability checks.
  """

  import Ecto.Query
  alias Ecto.Multi
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Task, TaskRun, WorkflowStep}
  alias Sacrum.Repo.TaskRuns, as: TaskRunsRepo
  alias Sacrum.TaskRuns.Status
  alias Sacrum.Tasks.Placement

  @dialyzer {:no_opaque, assign_and_acquire: 2}
  @spec get_or_create(Task.t(), keyword()) :: {:ok, TaskRun.t()} | {:error, term()}
  def get_or_create(%Task{} = task, opts \\ []) when is_list(opts) do
    case TaskRunsRepo.fetch_active(conditions: [user_id: task.user_id, task_id: task.id]) do
      {:ok, %TaskRun{parent_task_run_id: parent_id} = run} when is_binary(parent_id) ->
        # The tree chooses a child's daemon. Assigning one here could conflict with it.
        with :ok <- validate_dependencies(run), do: Status.validate_dispatchable(run)

      _ ->
        assign_and_acquire(task, opts)
    end
  end

  defp assign_and_acquire(task, opts) do
    multi =
      Multi.new()
      |> Multi.run(:dependencies, fn _, _ -> check_before_placement(task) end)
      |> Placement.append_queue_assignment(:placement, task)
      |> Multi.run(:task_run, fn _repo, %{{:placement, :task} => task} ->
        with {:ok, run} <- acquire(task, opts), :ok <- validate_dependencies(run), do: {:ok, run}
      end)

    case Repo.transaction(multi) do
      {:ok, %{task_run: %TaskRun{} = task_run}} -> {:ok, task_run}
      {:error, _operation, reason, _changes} -> {:error, reason}
    end
  end

  # Report blockers even when no daemon is available for placement.
  defp check_before_placement(task) do
    with {:error, :blocked} <- check_blockers(task.id),
         {:ok, run} <-
           TaskRunsRepo.fetch_active(conditions: [user_id: task.user_id, task_id: task.id]),
         true <- is_binary(run.latest_step_execution_id) do
      {:ok, :resume}
    else
      :ok -> {:ok, :ready}
      _ -> {:error, :blocked}
    end
  end

  # Resuming a visit (including wait_children) is not first admission.
  @spec validate_dependencies(TaskRun.t()) :: :ok | {:error, :blocked}
  def validate_dependencies(%TaskRun{latest_step_execution_id: nil, task_id: id}),
    do: check_blockers(id)

  def validate_dependencies(%TaskRun{}), do: :ok

  defp check_blockers(id) do
    case Repo.TaskDependencies.incomplete_direct_blocker_task_ids([id]) do
      [] -> :ok
      _ -> {:error, :blocked}
    end
  end

  defp acquire(%Task{completed_at: nil} = task, opts) do
    case TaskRunsRepo.fetch_active(conditions: [user_id: task.user_id, task_id: task.id]) do
      {:ok, run} -> Status.validate_dispatchable(run)
      {:error, :not_found} -> create(task, opts)
    end
  end

  defp acquire(%Task{current_step_id: nil}, _opts), do: {:error, :task_already_completed}

  # Assigning a finish-only workflow marks the task completed before its first run.
  defp acquire(task, opts) do
    first_finish =
      from s in WorkflowStep,
        where: s.id == ^task.current_step_id and s.step_type == :finish,
        where: not exists(from r in TaskRun, where: r.task_id == ^task.id)

    if Repo.exists?(first_finish),
      do: create(task, opts),
      else: {:error, :task_already_completed}
  end

  @spec create(Task.t(), keyword()) :: {:ok, TaskRun.t()} | {:error, term()}
  defp create(%Task{} = task, opts) do
    TaskRunsRepo.insert_locked(task.user_id, task.project_id, task.id, %{
      status: :queued,
      max_concurrency: Keyword.get(opts, :max_concurrency)
    })
  end
end
