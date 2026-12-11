defmodule Sacrum.Realtime.Cdc.SlotLag do
  @moduledoc """
  Reports how far the CDC replication slot trails the current WAL position.

  Emits `[:sacrum, :cdc, :slot_lag]` with the lag in `:bytes`, and logs a
  warning once the lag passes the configured `lag_warning_bytes`. A missing
  slot or an unreachable database reports nothing.
  """

  alias Sacrum.Realtime.Cdc.Config
  alias Sacrum.Repo

  require Logger

  @lag_query """
  SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::bigint
  FROM pg_replication_slots
  WHERE slot_name = $1
  """

  @spec measure() :: :ok
  def measure, do: measure(Config.slot_name(), Config.lag_warning_bytes())

  @spec measure(String.t(), pos_integer()) :: :ok
  def measure(slot_name, warning_bytes) do
    case Repo.query(@lag_query, [slot_name]) do
      {:ok, %{rows: [[bytes]]}} when is_integer(bytes) ->
        report(slot_name, bytes, warning_bytes)

      _no_lag ->
        :ok
    end
  end

  defp report(slot_name, bytes, warning_bytes) do
    :telemetry.execute([:sacrum, :cdc, :slot_lag], %{bytes: bytes}, %{slot_name: slot_name})

    if bytes > warning_bytes do
      Logger.warning(
        "CDC replication slot #{slot_name} is lagging by #{bytes} bytes " <>
          "(warning threshold #{warning_bytes} bytes)"
      )
    end

    :ok
  end
end
