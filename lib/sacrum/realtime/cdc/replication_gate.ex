defmodule Sacrum.Realtime.Cdc.ReplicationGate do
  @moduledoc """
  WalEx message middleware that applies a `Sacrum.Realtime.Cdc.TransactionBudget`
  inside the replication connection process.

  Admitted messages reach the WalEx publisher synchronously, so decoding WAL
  never runs ahead of projection and no mailbox buffers a backlog. The budget
  lives in the connection's process dictionary, the only state WalEx gives a
  middleware; a reconnect starts a fresh budget, matching Postgres resending
  relations on a new replication session.

  A skipped transaction is a CDC gap. It is logged, emitted as
  `[:sacrum, :cdc, :transaction_skipped]` telemetry, and recovered by
  disconnecting its owners' sockets: their clients reconnect and refetch
  snapshots, as the reconnect/gap recovery contract requires.
  """

  alias Sacrum.Realtime.Cdc.TransactionBudget
  alias SacrumWeb.UserSocket
  alias WalEx.Replication.Publisher

  require Logger

  @spec middleware(keyword()) :: (struct(), term() -> :ok)
  def middleware(limits) do
    fn message, app_name -> handle_message(message, app_name, limits) end
  end

  defp handle_message(message, app_name, limits) do
    budget = Process.get(__MODULE__) || TransactionBudget.new(limits)
    {actions, budget} = TransactionBudget.admit(budget, message)
    Process.put(__MODULE__, budget)

    Enum.each(actions, &perform(&1, app_name))
  end

  defp perform({:forward, message}, app_name) do
    Publisher.process_message_sync(message, app_name)
  end

  defp perform({:gap, gap}, _app_name) do
    Logger.warning(
      "CDC skipped transaction #{gap.xid} committed at #{inspect(gap.lsn)} " <>
        "(#{gap.changes} changes, #{gap.bytes} bytes); " <>
        "disconnecting #{length(gap.user_ids)} owners so their clients resync"
    )

    :telemetry.execute(
      [:sacrum, :cdc, :transaction_skipped],
      %{changes: gap.changes, bytes: gap.bytes},
      %{}
    )

    Enum.each(gap.user_ids, &UserSocket.disconnect/1)
  end
end
