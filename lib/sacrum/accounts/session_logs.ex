defmodule Sacrum.Accounts.SessionLogs do
  @moduledoc """
  User-scoped session log operations.

  All operations are scoped to a specific user.
  """

  use Sacrum.GenericResource,
    repo: Sacrum.Repo.SessionLogs,
    preloads: [],
    default_order: [asc: :inserted_at]

  alias Sacrum.Accounts.SessionLogs.Ingestion
  alias Sacrum.Accounts.StepExecutions
  alias Sacrum.Repo.Schemas.SessionLog
  alias Sacrum.Repo.SessionLogs, as: SessionLogsRepo
  alias Sacrum.TaskRuns.LogHistory

  @doc """
  Ingest a harness event for a user's step execution.
  Takes step_execution_id from attrs and derives project_id from the execution.

  Streaming text deltas are published without a row; see
  `Sacrum.Accounts.SessionLogs.Ingestion`.
  """
  @spec insert(String.t(), map()) ::
          {:ok, SessionLog.t()}
          | {:error,
             Ecto.Changeset.t()
             | :event_identity_conflict
             | :not_found
             | :invalid_attributes
             | :ingestion_failed}
  def insert(user_id, attrs) when is_binary(user_id) and is_map(attrs) do
    normalized = Enum.map(attrs, fn {key, value} -> {to_string(key), value} end)
    keys = Enum.map(normalized, &elem(&1, 0))

    if length(Enum.uniq(keys)) == length(keys) do
      insert_normalized(user_id, Map.new(normalized))
    else
      {:error, :invalid_attributes}
    end
  end

  defp insert_normalized(user_id, attrs) do
    case Ecto.UUID.cast(Map.get(attrs, "step_execution_id")) do
      {:ok, execution_id} ->
        case StepExecutions.get_by(user_id, conditions: [id: execution_id]) do
          {:ok, execution} ->
            Ingestion.ingest(execution, Map.put(attrs, "project_id", execution.project_id))

          {:error, reason} ->
            {:error, reason}
        end

      :error ->
        {:error, :not_found}
    end
  end

  @spec list_for_step_execution(String.t(), String.t(), keyword()) ::
          {:ok, [SessionLog.t()]} | {:error, :not_found | :history_read_limit_exceeded}
  def list_for_step_execution(user_id, step_execution_id, opts \\ [])
      when is_binary(user_id) and is_binary(step_execution_id) and is_list(opts) do
    limits = LogHistory.legacy_limits(opts)

    with {:ok, _execution} <- StepExecutions.get_by(user_id, conditions: [id: step_execution_id]) do
      stats =
        user_id
        |> SessionLogsRepo.execution_read_stats([step_execution_id])
        |> Map.get(step_execution_id, %{log_count: 0, total_bytes: 0})

      if LogHistory.exceeds_legacy_limits?(stats, limits) do
        {:error, :history_read_limit_exceeded}
      else
        {:ok, SessionLogsRepo.list_for_step_executions(user_id, [step_execution_id])}
      end
    end
  end

  @spec batch_for_step_executions(String.t(), [String.t()], keyword()) :: %{
          String.t() => {:ok, [SessionLog.t()]} | {:error, :history_read_limit_exceeded}
        }
  def batch_for_step_executions(user_id, step_execution_ids, opts \\ [])
      when is_binary(user_id) and is_list(step_execution_ids) and is_list(opts) do
    unique_ids = Enum.uniq(step_execution_ids)
    limits = LogHistory.legacy_limits(opts)
    stats_by_id = SessionLogsRepo.execution_read_stats(user_id, unique_ids)

    batch_totals =
      Enum.reduce(stats_by_id, %{log_count: 0, total_bytes: 0}, fn {_id, stats}, acc ->
        %{
          log_count: acc.log_count + stats.log_count,
          total_bytes: acc.total_bytes + stats.total_bytes
        }
      end)

    if LogHistory.exceeds_legacy_limits?(batch_totals, limits) do
      Map.new(unique_ids, &{&1, {:error, :history_read_limit_exceeded}})
    else
      logs_by_id =
        user_id
        |> SessionLogsRepo.list_for_step_executions(unique_ids)
        |> Enum.group_by(& &1.step_execution_id)

      Map.new(unique_ids, fn id ->
        {id, {:ok, Map.get(logs_by_id, id, [])}}
      end)
    end
  end
end
