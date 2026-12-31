defmodule Sacrum.ExecutionPoolObserver do
  @moduledoc false

  # Arrival notification followed by a synchronous status call is a processing barrier.
  @spec install(pid()) :: :ok
  def install(pool), do: :sys.install(pool, {&notify/3, self()})

  # Delivers the pending expiry of a budget now. Without one this does nothing.
  @spec expire_budget(GenServer.server(), String.t()) :: :ok
  def expire_budget(pool, daemon_id) do
    with %{^daemon_id => timer} <- :sys.get_state(pool).budget_timers do
      send(pool, {:timeout, timer, {:budget_expired, daemon_id}})
    end

    _ = :sys.get_state(pool)
    :ok
  end

  defp notify(test, {:in, {:"$gen_call", _, {:request_slot, pid, _}}}, _state) do
    send(test, {:pool_event, :request, pid})
    test
  end

  defp notify(test, {:in, {:"$gen_cast", {:request_slot, pid, _ref, _opts}}}, _state) do
    send(test, {:pool_event, :request, pid})
    test
  end

  defp notify(test, {:in, {:DOWN, _, :process, pid, _}}, _state) do
    send(test, {:pool_event, :down, pid})
    test
  end

  defp notify(test, _event, _state), do: test
end
