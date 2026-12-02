defmodule Sacrum.Orchestrator.TaskOrchestrator.Bootstrap do
  @moduledoc "Restores the durable run, execution cursor and admission settings on startup."
  require Logger
  alias Sacrum.Orchestrator.{FSMData, TaskRunPlacement}
  alias Sacrum.Orchestrator.TaskRuns.{Lookup, Root}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun}

  @spec load({binary(), binary(), binary() | nil, boolean()}) ::
          {:ok, FSMData.t()} | {:error, term()}
  def load({user_id, task_id, task_run_id, dependent?}) do
    case Repo.get(Task, task_id) do
      nil ->
        Logger.error("[TaskOrchestrator:#{task_id}] Task not found")
        {:error, :task_not_found}

      %Task{completed_at: timestamp} when not is_nil(timestamp) and dependent? ->
        {:error, :already_completed}

      task ->
        with {:ok, task_run_id} <- ensure_task_run_id(task, task_run_id),
             {:ok, task_run} <- Lookup.fetch(task_run_id),
             {:ok, placed_task, placement_options} <-
               TaskRunPlacement.resolve_admission_options(task, task_run) do
          daemon_id = Keyword.fetch!(placement_options, :daemon_id)
          daemon_max_concurrency = Keyword.fetch!(placement_options, :daemon_max_concurrency)
          concurrency_scope = concurrency_scope(placement_options)
          current_execution = current_execution(task_run, placed_task.current_step_id)

          data = %FSMData{
            user_id: user_id,
            task: placed_task,
            task_run: task_run,
            task_run_id: task_run_id,
            concurrency_scope: concurrency_scope,
            daemon_id: daemon_id,
            daemon_max_concurrency: daemon_max_concurrency,
            project_id: placed_task.project_id,
            current_execution: current_execution,
            current_execution_id: current_execution && current_execution.id
          }

          Logger.info(
            "[TaskOrchestrator:#{task_id}] Starting user=#{user_id} project=#{placed_task.project_id} task_run=#{task_run_id} workflow=#{inspect(placed_task.workflow_id)} step=#{inspect(placed_task.current_step_id)}"
          )

          {:ok, data}
        else
          {:error, reason} ->
            Logger.error(
              "[TaskOrchestrator:#{task_id}] Failed to initialize TaskRun: #{inspect(reason)}"
            )

            {:error, reason}
        end
    end
  end

  @spec ensure_task_run_id(Task.t(), binary() | nil) :: {:ok, binary()} | {:error, term()}
  defp ensure_task_run_id(_task, task_run_id) when is_binary(task_run_id), do: {:ok, task_run_id}

  defp ensure_task_run_id(task, nil) do
    with {:ok, task_run} <- Root.get_or_create(task) do
      {:ok, task_run.id}
    end
  end

  defp concurrency_scope(options) do
    case Keyword.get(options, :task_group_id) do
      id when is_binary(id) ->
        %{id: id, max_concurrency: Keyword.get(options, :max_concurrency)}

      _ ->
        nil
    end
  end

  defp current_execution(%TaskRun{id: run_id, latest_step_execution_id: execution_id}, step_id)
       when is_binary(execution_id) and is_binary(step_id) do
    Repo.get_by(StepExecution, id: execution_id, task_run_id: run_id, step_id: step_id)
  end

  defp current_execution(_task_run, _step_id), do: nil
end
