defmodule Sacrum.Realtime.Cdc.SlotLagTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Realtime.Cdc.SlotLag
  alias Sacrum.Repo

  @payload_bytes 64 * 1024

  setup do
    slot = "sacrum_slot_lag_test_#{System.unique_integer([:positive])}"
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:sacrum, :cdc, :slot_lag],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:slot_lag, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler_id)

      unboxed(fn ->
        Repo.query!(
          "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = $1",
          [slot]
        )
      end)
    end)

    %{slot: slot}
  end

  test "reports at least the WAL written since the slot's confirmed position and warns past the threshold",
       %{slot: slot} do
    unboxed(fn ->
      Repo.query!("SELECT pg_create_logical_replication_slot($1, 'pgoutput')", [slot])

      Repo.query!("SELECT pg_logical_emit_message(true, 'sacrum-slot-lag', repeat('x', $1))", [
        @payload_bytes
      ])

      quiet = capture_log(fn -> SlotLag.measure(slot, @payload_bytes * 1_000) end)
      warned = capture_log(fn -> SlotLag.measure(slot, @payload_bytes) end)

      assert_receive {:slot_lag, %{bytes: quiet_bytes}, %{slot_name: ^slot}}
      assert_receive {:slot_lag, %{bytes: warned_bytes}, %{slot_name: ^slot}}

      assert quiet_bytes > @payload_bytes
      assert warned_bytes >= quiet_bytes
      refute quiet =~ "is lagging by"
      assert warned =~ "is lagging by"
    end)
  end

  test "reports nothing for a slot that does not exist", %{slot: slot} do
    unboxed(fn -> assert SlotLag.measure(slot, 1) == :ok end)

    refute_receive {:slot_lag, _measurements, _metadata}
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
