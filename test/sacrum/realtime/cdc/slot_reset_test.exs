defmodule Sacrum.Realtime.Cdc.SlotResetTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Realtime.Cdc.{Config, SlotReset}
  alias Sacrum.Repo

  @backlog_bytes 64 * 1024

  setup do
    slot = "sacrum_slot_reset_test_#{System.unique_integer([:positive])}"
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:sacrum, :cdc, :slot_reset],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:slot_reset, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      unboxed(fn -> drop_slot(slot) end)
    end)

    %{slot: slot}
  end

  test "drops a slot whose backlog passes the threshold and reports the discarded lag",
       %{slot: slot} do
    unboxed(fn ->
      create_slot_with_backlog(slot)

      log =
        capture_log(fn ->
          assert SlotReset.run(slot, opts(threshold_bytes: @backlog_bytes)) == :reset
        end)

      refute slot_exists?(slot)
      assert log =~ "dropped it so replication restarts"
    end)

    assert_receive {:slot_reset, %{bytes: bytes}, %{slot_name: ^slot}}
    assert bytes > @backlog_bytes
  end

  test "keeps a slot within the threshold", %{slot: slot} do
    unboxed(fn ->
      create_slot_with_backlog(slot)

      assert SlotReset.run(slot, opts(threshold_bytes: @backlog_bytes * 1_000)) == :kept
      assert slot_exists?(slot)
    end)

    refute_receive {:slot_reset, _measurements, _metadata}
  end

  test "reports a missing slot without creating one", %{slot: slot} do
    unboxed(fn ->
      assert SlotReset.run(slot, opts(threshold_bytes: 1)) == :missing
      refute slot_exists?(slot)
    end)
  end

  test "keeps a slot held by a walsender until it is released, then drops it",
       %{slot: slot} do
    unboxed(fn -> create_slot_with_backlog(slot) end)

    walex_config =
      Config.walex_config()
      |> Keyword.merge(slot_name: slot, durable_slot: true, name: :sacrum_slot_reset_test)

    walex = start_supervised!({WalEx.Supervisor, walex_config})
    unboxed(fn -> await_active(slot, System.monotonic_time(:millisecond) + 10_000) end)

    unboxed(fn ->
      Repo.query!("SELECT pg_logical_emit_message(true, 'sacrum-slot-reset', repeat('x', $1))", [
        @backlog_bytes
      ])

      log =
        capture_log(fn ->
          assert SlotReset.run(slot, opts(threshold_bytes: 1, retry_attempts: 2)) == :busy
        end)

      assert slot_exists?(slot)
      assert log =~ "still in use"
    end)

    refute_receive {:slot_reset, _measurements, _metadata}

    stop_supervised!(WalEx.Supervisor)
    refute Process.alive?(walex)

    unboxed(fn ->
      Repo.query!("SELECT pg_logical_emit_message(true, 'sacrum-slot-reset', repeat('x', $1))", [
        @backlog_bytes
      ])

      capture_log(fn ->
        assert SlotReset.run(slot, opts(threshold_bytes: 1, retry_attempts: 50)) == :reset
      end)

      refute slot_exists?(slot)
    end)

    assert_receive {:slot_reset, %{bytes: _bytes}, %{slot_name: ^slot}}
  end

  defp opts(overrides) do
    Keyword.merge([retry_attempts: 0, retry_interval_ms: 100], overrides)
  end

  defp create_slot_with_backlog(slot) do
    Repo.query!("SELECT pg_create_logical_replication_slot($1, 'pgoutput')", [slot])

    Repo.query!("SELECT pg_logical_emit_message(true, 'sacrum-slot-reset', repeat('x', $1))", [
      @backlog_bytes
    ])
  end

  defp slot_exists?(slot) do
    %{rows: [[exists?]]} =
      Repo.query!("SELECT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = $1)", [
        slot
      ])

    exists?
  end

  defp await_active(slot, deadline) do
    %{rows: [[active?]]} =
      Repo.query!(
        "SELECT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = $1 AND active)",
        [slot]
      )

    cond do
      active? ->
        :ok

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(50)
        await_active(slot, deadline)

      true ->
        flunk("replication slot #{slot} never became active")
    end
  end

  defp drop_slot(slot) do
    Repo.query!(
      "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = $1 AND NOT active",
      [slot]
    )
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
