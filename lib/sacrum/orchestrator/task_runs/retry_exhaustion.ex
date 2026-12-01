defmodule Sacrum.Orchestrator.TaskRuns.RetryExhaustion do
  @moduledoc """
  Retry-exhausted TaskRun finalization.
  """

  alias Sacrum.Accounts.StepExecutions
  alias Sacrum.Orchestrator.TaskRuns.StateTransitions
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}

  @spec mark(binary() | TaskRun.t(), binary() | nil, map()) ::
          {:ok, TaskRun.t()} | {:ok, :unchanged} | {:error, term()}
  def mark(task_run_or_id, failed_execution_id, attrs \\ %{})

  def mark(%TaskRun{id: id}, execution_id, attrs), do: mark(id, execution_id, attrs)

  def mark(id, execution_id, attrs) when is_binary(id) and is_map(attrs) do
    StateTransitions.transition_if_stoppable(id, fn run ->
      changeset(
        run,
        get_task_run_execution(run, execution_id),
        Map.put(attrs, :failed_execution_id, execution_id)
      )
    end)
  end

  @spec changeset(TaskRun.t(), StepExecution.t() | nil, map(), DateTime.t()) :: Ecto.Changeset.t()
  def changeset(%TaskRun{} = task_run, failed_execution, attrs \\ %{}, now \\ DateTime.utc_now())
      when is_map(attrs) do
    base_attrs = %{
      outcome_context: outcome_context(failed_execution, attrs)
    }

    update_attrs = maybe_put_latest_step_execution_id(base_attrs, failed_execution)

    StateTransitions.retry_exhausted_changeset(task_run, update_attrs, now)
  end

  @spec get_task_run_execution(TaskRun.t(), binary() | nil) :: StepExecution.t() | nil
  defp get_task_run_execution(_task_run, nil), do: nil

  defp get_task_run_execution(
         %TaskRun{id: task_run_id, user_id: user_id, project_id: project_id},
         failed_execution_id
       )
       when is_binary(failed_execution_id) do
    case StepExecutions.get_by(user_id,
           conditions: [
             id: failed_execution_id,
             task_run_id: task_run_id,
             project_id: project_id
           ]
         ) do
      {:ok, %StepExecution{} = execution} -> execution
      {:error, :not_found} -> nil
    end
  end

  @spec maybe_put_latest_step_execution_id(map(), StepExecution.t() | nil) :: map()
  defp maybe_put_latest_step_execution_id(attrs, %StepExecution{id: id}) when is_binary(id),
    do: Map.put(attrs, :latest_step_execution_id, id)

  defp maybe_put_latest_step_execution_id(attrs, nil), do: attrs

  @spec outcome_context(StepExecution.t() | nil, map()) :: map()
  defp outcome_context(failed_execution, attrs) do
    attrs
    |> base_context(failed_execution)
    |> compact_context()
  end

  @spec base_context(map(), StepExecution.t() | nil) :: map()
  defp base_context(attrs, failed_execution) do
    %{
      "failed_execution_id" => Map.get(attrs, :failed_execution_id),
      "current_attempt" => Map.get(attrs, :current_attempt),
      "max_attempts" => Map.get(attrs, :max_attempts),
      "task_id" => Map.get(attrs, :task_id),
      "current_step_id" => Map.get(attrs, :current_step_id),
      "execution_found" => match?(%StepExecution{}, failed_execution)
    }
  end

  @spec compact_context(map()) :: map()
  defp compact_context(context) do
    Map.reject(context, fn {_key, value} -> is_nil(value) end)
  end
end
