defmodule Sacrum.CdcAssertions do
  @moduledoc """
  Helpers for asserting CDC-derived ProjectChannel events in tests.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Sacrum.Realtime.Cdc.Config
  alias Sacrum.Repo

  @doc "Starts a real WAL consumer on a temporary slot and waits until later commits are captured."
  @spec start_consumer!((keyword() -> keyword())) :: {pid(), String.t()}
  def start_consumer!(configure \\ & &1) do
    slot = "sacrum_cdc_test_#{System.pid()}_#{System.unique_integer([:positive])}"

    config =
      Config.walex_config()
      |> Keyword.merge(slot_name: slot, durable_slot: false)
      |> configure.()

    walex = start_supervised!({WalEx.Supervisor, config})
    await_slot(slot, System.monotonic_time(:millisecond) + 10_000)
    {walex, slot}
  end

  # Supervisor startup precedes logical slot creation. Earlier commits would
  # fall outside the temporary slot's WAL history.
  defp await_slot(slot, deadline) do
    %{rows: [[ready?]]} =
      Repo.query!(
        "SELECT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = $1 AND active AND confirmed_flush_lsn IS NOT NULL)",
        [slot]
      )

    if ready? do
      :ok
    else
      assert System.monotonic_time(:millisecond) < deadline,
             "replication slot #{slot} never became ready"

      await_slot(slot, deadline)
    end
  end

  @spec subscribe_project(binary()) :: :ok | {:error, term()}
  def subscribe_project(project_id) do
    Phoenix.PubSub.subscribe(Sacrum.PubSub, "project:#{project_id}")
  end

  @spec subscribe_account(binary()) :: :ok | {:error, term()}
  def subscribe_account(user_id) do
    Phoenix.PubSub.subscribe(Sacrum.PubSub, "account:#{user_id}")
  end

  @spec assert_project_broadcast(binary(), map(), timeout()) :: map()
  def assert_project_broadcast(event, expected_payload, timeout \\ 100) do
    payload = receive_project_broadcast(event, expected_payload, timeout)

    for {key, expected_value} <- expected_payload do
      assert Map.fetch!(payload, key) == expected_value
    end

    payload
  end

  @spec refute_project_broadcast(binary(), timeout()) :: true
  def refute_project_broadcast(event, timeout \\ 100) do
    refute_receive %Phoenix.Socket.Broadcast{event: ^event}, timeout
  end

  @spec assert_account_broadcast(binary(), binary(), map(), timeout()) :: map()
  def assert_account_broadcast(user_id, event, expected_payload, timeout \\ 100) do
    topic = "account:#{user_id}"
    payload = receive_account_broadcast(topic, event, expected_payload, timeout)

    for {key, expected_value} <- expected_payload do
      assert Map.fetch!(payload, key) == expected_value
    end

    payload
  end

  defp receive_project_broadcast(event, expected_payload, timeout) do
    receive do
      %Phoenix.Socket.Broadcast{event: ^event, payload: payload} ->
        if payload_matches?(payload, expected_payload) do
          payload
        else
          receive_project_broadcast(event, expected_payload, timeout)
        end

      %Phoenix.Socket.Broadcast{} ->
        receive_project_broadcast(event, expected_payload, timeout)
    after
      timeout ->
        flunk(
          "expected project broadcast #{inspect(event)} with payload #{inspect(expected_payload)}"
        )
    end
  end

  defp receive_account_broadcast(topic, event, expected_payload, timeout) do
    receive do
      %Phoenix.Socket.Broadcast{topic: ^topic, event: ^event, payload: payload} ->
        if payload_matches?(payload, expected_payload) do
          payload
        else
          receive_account_broadcast(topic, event, expected_payload, timeout)
        end

      %Phoenix.Socket.Broadcast{} ->
        receive_account_broadcast(topic, event, expected_payload, timeout)
    after
      timeout ->
        flunk(
          "expected account broadcast #{inspect(event)} on #{inspect(topic)} with payload #{inspect(expected_payload)}"
        )
    end
  end

  defp payload_matches?(payload, expected_payload) do
    Enum.all?(expected_payload, fn {key, expected_value} ->
      Map.get(payload, key) == expected_value
    end)
  end
end
