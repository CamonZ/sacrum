defmodule Sacrum.Orchestrator.Retry do
  @moduledoc """
  Loads consecutive failures of the current visit from durable execution history
  and applies the retry policy's decision to the running orchestrator.
  """

  import Ecto.Query
  require Logger

  alias Sacrum.Orchestrator.{ExecutionPool, FSMData}
  alias Sacrum.Orchestrator.Retry.Policy
  alias Sacrum.Orchestrator.TaskRuns.{Failure, RetryExhaustion}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.StepExecution

  @spec handle_execution_failure(binary(), FSMData.t()) ::
          {:next_state, :failed, FSMData.t()}
          | {:next_state, :retry_backoff, FSMData.t(), list()}
          | :keep_state_and_data
  def handle_execution_failure(_execution_id, %{task_run_id: nil} = data),
    do: {:next_state, :failed, data}

  def handle_execution_failure(execution_id, data) do
    case consecutive_failures(data) do
      [%{id: ^execution_id} = latest | _] = failures ->
        attempt = length(failures)
        reason = if latest.rejected, do: "invalid_structured_output", else: latest.code

        Logger.error(
          "[TaskOrchestrator:#{data.task.id}] Execution #{execution_id} failed attempt=#{attempt}/#{Policy.max_attempts()}"
        )

        case Policy.decide(attempt, reason, jitter: &:rand.uniform/1) do
          {:retry, delay} ->
            ExecutionPool.release_slot(data.slot_id)

            {:next_state, :retry_backoff, %{data | slot_id: nil},
             [{:state_timeout, delay, :retry}]}

          {:stop, disposition} ->
            finish(disposition, data, execution_id, attempt, reason)
            {:next_state, :failed, data}
        end

      _stale_event ->
        :keep_state_and_data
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

  defp finish(disposition, data, execution_id, attempt, reason) do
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
