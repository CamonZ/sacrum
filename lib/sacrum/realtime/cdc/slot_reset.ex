defmodule Sacrum.Realtime.Cdc.SlotReset do
  @moduledoc """
  Drops the CDC replication slot at boot when it trails the current WAL
  position by more than `reset_threshold_bytes`, so WalEx recreates it at the
  current position instead of replaying the backlog.

  It runs before the Endpoint accepts sockets, so every client connects after
  the reset and loads fresh snapshots; nothing projected from the skipped WAL
  is lost because CDC only feeds broadcasts. Dropping is used instead of
  `pg_replication_slot_advance`, which decodes the whole backlog.

  A slot still held by a walsender, such as one left behind by a killed node,
  is retried every `reset_retry_interval_ms` for `reset_retry_attempts` and then
  kept. Its backend is never terminated because it may belong to a live peer.
  A reset logs a warning and emits `[:sacrum, :cdc, :slot_reset]` with the
  discarded lag in `:bytes`.
  """

  alias Sacrum.Realtime.Cdc.Config
  alias Sacrum.Repo

  require Logger

  @slot_query """
  SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::bigint, active
  FROM pg_replication_slots
  WHERE slot_name = $1
  """

  @type outcome :: :missing | :kept | :reset | :busy

  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, []}, restart: :temporary}
  end

  @spec start_link() :: :ignore
  def start_link do
    if Config.start_consumer?(), do: run(Config.slot_name(), Config.slot_reset())
    :ignore
  end

  @spec run(String.t(), keyword()) :: outcome()
  def run(slot_name, opts) do
    attempt(slot_name, opts, Keyword.fetch!(opts, :retry_attempts))
  end

  defp attempt(slot_name, opts, attempts_left) do
    threshold = Keyword.fetch!(opts, :threshold_bytes)

    case Repo.query(@slot_query, [slot_name]) do
      {:ok, %{rows: [[bytes, active?]]}} when is_integer(bytes) and bytes > threshold ->
        reset_or_retry(slot_name, bytes, active?, opts, attempts_left)

      {:ok, %{rows: [_slot]}} ->
        :kept

      _missing ->
        :missing
    end
  end

  defp reset_or_retry(slot_name, bytes, false, opts, attempts_left) do
    case Repo.query("SELECT pg_drop_replication_slot($1)", [slot_name]) do
      {:ok, _result} -> report_reset(slot_name, bytes, Keyword.fetch!(opts, :threshold_bytes))
      {:error, _active} -> retry(slot_name, bytes, opts, attempts_left)
    end
  end

  defp reset_or_retry(slot_name, bytes, true, opts, attempts_left) do
    retry(slot_name, bytes, opts, attempts_left)
  end

  defp retry(slot_name, bytes, _opts, 0) do
    Logger.warning(
      "CDC replication slot #{slot_name} is #{bytes} bytes behind but still in use; " <>
        "keeping it and replaying the backlog"
    )

    :busy
  end

  defp retry(slot_name, _bytes, opts, attempts_left) do
    Process.sleep(Keyword.fetch!(opts, :retry_interval_ms))
    attempt(slot_name, opts, attempts_left - 1)
  end

  defp report_reset(slot_name, bytes, threshold) do
    Logger.warning(
      "CDC replication slot #{slot_name} was #{bytes} bytes behind " <>
        "(reset threshold #{threshold} bytes); dropped it so replication restarts " <>
        "at the current WAL position and clients resync from snapshots"
    )

    :telemetry.execute([:sacrum, :cdc, :slot_reset], %{bytes: bytes}, %{slot_name: slot_name})
    :reset
  end
end
