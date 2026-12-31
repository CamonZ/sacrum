defmodule Sacrum.Orchestrator.ExecutionPool do
  @moduledoc """
  Coordinates in-memory step admission and task-run placement.

  Legacy groups bind to their first daemon. Distributed trees omit that binding
  and share a root limit across independently charged daemon slots. The
  coordinator has no fleet-wide capacity limit.

  Each daemon's resource budget is its latest observation, withdrawn once the
  report that carried it no longer counts as online. A reservation lives as long
  as its slot, so releasing the slot or losing its owner returns both.
  """

  use GenServer

  require Logger

  alias __MODULE__.Core
  alias Sacrum.DaemonHealth
  alias Sacrum.Tasks.Resources

  @type slot_id :: pos_integer()

  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Requests admission for one attempt and waits fairly for capacity."
  @spec request_slot(pid(), timeout()) :: {:ok, slot_id()} | {:error, atom()}
  def request_slot(pid, timeout \\ :infinity)

  def request_slot(pid, timeout) when is_pid(pid) do
    request_slot(__MODULE__, pid, timeout, [])
  end

  @spec request_slot(pid(), timeout(), keyword()) :: {:ok, slot_id()} | {:error, atom()}
  def request_slot(pid, timeout, opts) when is_pid(pid) and is_list(opts) do
    request_slot(__MODULE__, pid, timeout, opts)
  end

  @spec request_slot(GenServer.server(), pid(), timeout()) ::
          {:ok, slot_id()} | {:error, atom()}
  def request_slot(server, pid, timeout), do: request_slot(server, pid, timeout, [])

  @spec request_slot(GenServer.server(), pid(), timeout(), keyword()) ::
          {:ok, slot_id()} | {:error, atom()}
  def request_slot(server, pid, timeout, opts) when is_list(opts) do
    GenServer.call(server, {:request_slot, pid, opts}, timeout)
  end

  @doc "Requests a slot without blocking. The owner receives {:execution_slot, ref, result}."
  @spec request_slot_async(pid(), keyword()) :: reference()
  def request_slot_async(owner, opts), do: request_slot_async(__MODULE__, owner, opts)

  @spec request_slot_async(GenServer.server(), pid(), keyword()) :: reference()
  def request_slot_async(server, owner, opts) do
    ref = make_ref()
    GenServer.cast(server, {:request_slot, owner, ref, opts})
    ref
  end

  @spec release_slot(GenServer.server(), slot_id() | nil) :: :ok
  def release_slot(server \\ __MODULE__, slot_id)
  def release_slot(_server, nil), do: :ok
  def release_slot(server, slot_id), do: GenServer.call(server, {:release_slot, slot_id})

  @spec pool_status(GenServer.server()) :: map()
  def pool_status(server \\ __MODULE__), do: GenServer.call(server, :pool_status)

  @doc "Releases a completed root task-run placement when it has no active or queued work."
  @spec release_task_group(GenServer.server(), String.t() | nil) :: :ok
  def release_task_group(server \\ __MODULE__, task_group_id)
  def release_task_group(_server, nil), do: :ok

  def release_task_group(server, task_group_id),
    do: GenServer.call(server, {:release_task_group, task_group_id})

  @doc "Updates the authoritative daemon admission limit without revoking active slots."
  @spec update_daemon_limit(GenServer.server(), String.t(), pos_integer() | :infinity | nil) ::
          :ok
  def update_daemon_limit(server \\ __MODULE__, daemon_id, limit) when is_binary(daemon_id),
    do: GenServer.call(server, {:update_daemon_limit, daemon_id, limit})

  @doc "Replaces a daemon's resource budget with a fresh observation."
  @spec update_daemon_budget(GenServer.server(), String.t(), Resources.amounts()) :: :ok
  def update_daemon_budget(server \\ __MODULE__, daemon_id, budget)
      when is_binary(daemon_id) and is_map(budget),
      do: GenServer.call(server, {:update_daemon_budget, daemon_id, budget})

  @impl true
  def init(opts) do
    {:ok,
     %{
       core: Core.new(opts),
       refs_by_key: %{},
       keys_by_ref: %{},
       budget_timers: %{},
       budget_ttl_ms: Keyword.get(opts, :budget_ttl_ms, DaemonHealth.online_seconds() * 1000)
     }}
  end

  @impl true
  def handle_call({:request_slot, pid, opts}, from, state) do
    {:noreply,
     apply_transition(state, Core.request_slot(state.core, %{pid: pid, opts: opts}, from))}
  end

  def handle_call(:pool_status, _from, state), do: {:reply, Core.status(state.core), state}

  def handle_call({:release_slot, id}, _from, state),
    do: {:reply, :ok, apply_transition(state, Core.release_slot(state.core, id))}

  def handle_call({:release_task_group, id}, _from, state),
    do: {:reply, :ok, apply_transition(state, Core.release_task_group(state.core, id))}

  def handle_call({:update_daemon_limit, id, limit}, _from, state),
    do: {:reply, :ok, apply_transition(state, Core.update_daemon_limit(state.core, id, limit))}

  def handle_call({:update_daemon_budget, id, budget}, _from, state) do
    timer = :erlang.start_timer(state.budget_ttl_ms, self(), {:budget_expired, id})
    {previous, timers} = Map.get_and_update(state.budget_timers, id, &{&1, timer})
    if previous, do: :erlang.cancel_timer(previous)

    state = %{state | budget_timers: timers}
    {:reply, :ok, apply_transition(state, Core.update_daemon_budget(state.core, id, budget))}
  end

  @impl true
  def handle_cast({:request_slot, owner, ref, opts}, state) do
    request = %{pid: owner, opts: opts}

    {:noreply,
     apply_transition(state, Core.request_slot(state.core, request, {:async, owner, ref}))}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.keys_by_ref, ref) do
    key = Map.fetch!(state.keys_by_ref, ref)

    {:noreply,
     apply_transition(forget_monitor(state, key, ref), Core.owner_down(state.core, key))}
  end

  # A timer that fired just before a newer report replaced it no longer matches.
  def handle_info({:timeout, timer, {:budget_expired, id}}, state) do
    case state.budget_timers do
      %{^id => ^timer} ->
        state = %{state | budget_timers: Map.delete(state.budget_timers, id)}
        {:noreply, apply_transition(state, Core.update_daemon_budget(state.core, id, nil))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state) do
    Logger.warning("[ExecutionPool] Unexpected message")
    {:noreply, state}
  end

  defp apply_transition(state, {core, effects}),
    do: Enum.reduce(effects, %{state | core: core}, &perform/2)

  defp perform({:monitor, key, pid}, state) do
    ref = Process.monitor(pid)

    %{
      state
      | refs_by_key: Map.put(state.refs_by_key, key, ref),
        keys_by_ref: Map.put(state.keys_by_ref, ref, key)
    }
  end

  defp perform({:demonitor, key}, state) do
    ref = Map.fetch!(state.refs_by_key, key)
    Process.demonitor(ref, [:flush])
    forget_monitor(state, key, ref)
  end

  defp perform({:notify, owner, ref, result}, state) do
    send(owner, {:execution_slot, ref, result})
    state
  end

  defp perform({:reply, from, result}, state) do
    GenServer.reply(from, result)
    state
  end

  defp perform({:log, message}, state) do
    Logger.info(message)
    state
  end

  defp forget_monitor(state, key, ref) do
    %{
      state
      | refs_by_key: Map.delete(state.refs_by_key, key),
        keys_by_ref: Map.delete(state.keys_by_ref, ref)
    }
  end
end
