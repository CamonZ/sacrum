defmodule Sacrum.Orchestrator.TaskRuns.Lookup do
  @moduledoc """
  Fetch helpers for durable task orchestration runs.
  """

  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.Repo.TaskRuns, as: TaskRunsRepo

  @doc "An empty active-run search returns :not_found. Missing runs addressed by ID return :task_run_not_found."
  @spec fetch_active_for_task(binary()) :: {:ok, TaskRun.t()} | {:error, :not_found}
  def fetch_active_for_task(task_id) when is_binary(task_id) do
    TaskRunsRepo.fetch_active(conditions: [task_id: task_id])
  end

  @spec fetch(binary()) :: {:ok, TaskRun.t()} | {:error, :task_run_not_found}
  def fetch(task_run_id) when is_binary(task_run_id) do
    case Repo.get(TaskRun, task_run_id) do
      nil -> {:error, :task_run_not_found}
      task_run -> {:ok, task_run}
    end
  end

  @spec fetch_for_task(binary(), binary(), binary(), binary()) ::
          {:ok, TaskRun.t()} | {:error, :task_run_not_found}
  def fetch_for_task(user_id, project_id, task_id, task_run_id)
      when is_binary(user_id) and is_binary(project_id) and is_binary(task_id) and
             is_binary(task_run_id) do
    case TaskRunsRepo.fetch_in_scope(user_id, project_id, task_id, task_run_id) do
      {:ok, task_run} -> {:ok, task_run}
      {:error, :not_found} -> {:error, :task_run_not_found}
    end
  end

  @spec fetch_locked(binary()) :: {:ok, TaskRun.t()} | {:error, :task_run_not_found}
  defdelegate fetch_locked(id), to: TaskRunsRepo
end
