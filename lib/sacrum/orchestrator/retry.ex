defmodule Sacrum.Orchestrator.Retry do
  @moduledoc """
  Loads consecutive failures of the current visit from durable execution history
  and applies the retry policy's decision to the running orchestrator.
  """

  import Ecto.Query
  require Logger

  alias Sacrum.Orchestrator.FSMData
  alias Sacrum.Orchestrator.Retry.Policy
  alias Sacrum.Orchestrator.TaskRuns.{Failure, RetryExhaustion}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.StepExecution

  @spec decision(binary(), FSMData.t()) ::
          :stale | {:retry, non_neg_integer()} | {:retry_stopped, term()}
  def decision(_execution_id, %{task_run_id: nil}), do: {:retry_stopped, nil}

  def decision(execution_id, data) do
    case consecutive_failures(data) do
      [%{id: ^execution_id} = latest | _] = failures ->
        attempt = length(failures)
        reason = if latest.rejected, do: "invalid_structured_output", else: latest.code

        Logger.error(
          "[TaskOrchestrator:#{data.task.id}] Execution #{execution_id} failed attempt=#{attempt}/#{Policy.max_attempts()}"
        )

        case Policy.decide(attempt, reason, jitter: &:rand.uniform/1) do
          {:retry, delay} ->
            {:retry, delay}

          {:stop, disposition} ->
            {:retry_stopped, {:execution_failure, disposition, execution_id, attempt, reason}}
        end

      _stale_event ->
        :stale
    end
  end

  defp consecutive_failures(data) do
    query =
      from(e in StepExecution,
        where:
          e.user_id == ^data.user_id and e.project_id == ^data.project_id and
            e.task_run_id == ^data.task_run_id,
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: ^Policy.max_attempts(),
        select: %{
          id: e.id,
          step: e.step_id,
          status: e.status,
          rejected: not is_nil(e.rejected_output_digest),
          code: e.context["failure_code"]
        }
      )

    query
    |> Repo.all()
    |> Enum.take_while(&(&1.step == data.task.current_step_id and &1.status == "failed"))
  end

  @spec finish(FSMData.t(), tuple()) :: :ok
  def finish(data, {:execution_failure, disposition, execution_id, attempt, reason}) do
    context = %{
      task_id: data.task.id,
      current_step_id: data.task.current_step_id,
      failed_execution_id: execution_id,
      current_attempt: attempt,
      max_attempts: Policy.max_attempts()
    }

    result =
      case disposition do
        :exhausted ->
          RetryExhaustion.mark(data.task_run_id, execution_id, context)

        _ ->
          Failure.mark_if_active(
            data.task_run_id,
            :execution_failed,
            Map.merge(context, %{failure_code: reason, disposition: to_string(disposition)})
          )
      end

    case result do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to record #{disposition} execution #{execution_id}: #{inspect(error)}"
        )
    end
  end
end
