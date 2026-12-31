defmodule Sacrum.Orchestrator.ExecutionPool.Core do
  @moduledoc """
  Deterministic admission policy for the execution pool.

  Each accepted request gets a logical monitor key before it enters the queue
  or starts running. That key is also its eventual slot ID. Promotion keeps
  the owner and key together, so a pending owner death always identifies the
  right request. Only the GenServer interprets the returned effects.

  A request with resource amounts also needs them to fit the daemon's reported
  budget. The check and the reservation are one transition. A missing budget
  fits nothing, and a smaller one never revokes a held reservation.
  """

  alias Sacrum.Tasks.Resources

  defstruct next_key: 1,
            in_use: %{},
            in_use_by_scope: %{},
            in_use_by_daemon: %{},
            budgets: %{},
            reserved: %{},
            daemon_limits: %{},
            task_groups: %{},
            queue: [],
            queue_size: 0,
            max_queue_size: 10_000

  @type t :: %__MODULE__{}
  @type key :: pos_integer()
  @type reply :: {:ok, key()} | {:error, :duplicate_attempt | :pool_overloaded}
  @type effect ::
          {:monitor, key(), term()}
          | {:demonitor, key()}
          | {:reply, term(), reply()}
          | {:notify, term(), reference(), reply()}
          | {:log, String.t()}
  @type transition :: {t(), [effect()]}

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    case Keyword.fetch(opts, :max_queue_size) do
      :error -> %__MODULE__{}
      {:ok, n} when is_integer(n) and n >= 0 -> %__MODULE__{max_queue_size: n}
      {:ok, _} -> raise ArgumentError, "max_queue_size must be a non-negative integer"
    end
  end

  @spec request_slot(t(), %{pid: term(), opts: keyword()}, term()) :: transition()
  def request_slot(core, %{pid: owner, opts: opts}, from) do
    root = opts[:root_task_run_id]
    group = Keyword.get(opts, :task_group_id, root)
    daemon = Map.get(core.task_groups, group, opts[:daemon_id])

    request = %{
      monitor_key: core.next_key,
      from: from,
      scope: scope(root, opts[:max_concurrency]),
      daemon_id: daemon,
      task_group_id: group,
      attempt_id: opts[:attempt_id],
      resources: opts[:resources] || %{}
    }

    {bound, reversed} = bind(core, request, opts[:daemon_max_concurrency])
    duplicate = duplicate_reply(bound, request)

    cond do
      duplicate ->
        {bound, Enum.reverse(reversed, [reply(from, duplicate)])}

      slot_available?(bound, request) ->
        {admitted, grant} = grant_slot(%{bound | next_key: core.next_key + 1}, request)
        {admitted, Enum.reverse(reversed, [{:monitor, request.monitor_key, owner} | grant])}

      bound.queue_size >= core.max_queue_size ->
        {core, [reply(from, {:error, :pool_overloaded})]}

      true ->
        {%{
           bound
           | queue: [request | bound.queue],
             queue_size: bound.queue_size + 1,
             next_key: core.next_key + 1
         }, Enum.reverse(reversed, [{:monitor, request.monitor_key, owner}])}
    end
  end

  defp scope(id, limit) when is_binary(id) and is_integer(limit) and limit > 0,
    do: %{id: id, limit: limit}

  defp scope(_, _), do: nil

  defp bind(core, %{daemon_id: nil}, _limit), do: {core, []}

  defp bind(core, %{daemon_id: daemon, task_group_id: group}, limit) do
    limits = Map.put_new(core.daemon_limits, daemon, normalize_limit(limit))
    core = %{core | daemon_limits: limits}

    if group && !Map.has_key?(core.task_groups, group) do
      core = %{core | task_groups: Map.put(core.task_groups, group, daemon)}
      rebind_waiters(core, group, daemon)
    else
      {core, []}
    end
  end

  # Assigning a daemon can give formerly unassigned waiters the same attempt
  # identity. Active slots take precedence, then the earliest queued request.
  defp rebind_waiters(%{queue: []} = core, _group, _daemon), do: {core, []}

  defp rebind_waiters(core, group, daemon) do
    known =
      for {slot, %{daemon_id: ^daemon, attempt_id: id}} <- core.in_use,
          is_binary(id),
          into: %{},
          do: {id, {:ok, slot}}

    {waiting, effects, _known} =
      Enum.reduce(Enum.reverse(core.queue), {[], [], known}, fn request, acc ->
        request =
          if request.task_group_id == group, do: %{request | daemon_id: daemon}, else: request

        reconcile_waiter(request, daemon, acc)
      end)

    {%{core | queue: waiting, queue_size: length(waiting)}, effects}
  end

  defp reconcile_waiter(
         %{daemon_id: daemon, attempt_id: id} = request,
         daemon,
         {waiting, effects, known}
       )
       when is_binary(id) do
    case Map.fetch(known, id) do
      {:ok, reply} ->
        {waiting, [reply(request.from, reply), {:demonitor, request.monitor_key} | effects],
         known}

      :error ->
        {[request | waiting], effects, Map.put(known, id, {:error, :duplicate_attempt})}
    end
  end

  defp reconcile_waiter(request, _daemon, {waiting, effects, known}),
    do: {[request | waiting], effects, known}

  defp duplicate_reply(core, %{attempt_id: id, daemon_id: daemon})
       when is_binary(daemon) and is_binary(id) do
    matches? = fn entry -> entry.daemon_id == daemon and entry.attempt_id == id end

    Enum.find_value(core.in_use, fn {slot, entry} -> matches?.(entry) && {:ok, slot} end) ||
      (Enum.any?(core.queue, matches?) && {:error, :duplicate_attempt})
  end

  defp duplicate_reply(_core, _request), do: nil

  @spec release_slot(t(), key() | nil) :: transition()
  def release_slot(core, key) do
    if Map.has_key?(core.in_use, key) do
      remove_slot(core, key, [{:demonitor, key}])
    else
      {core, []}
    end
  end

  @spec owner_down(t(), key()) :: transition()
  def owner_down(core, key) do
    if Map.has_key?(core.in_use, key) do
      remove_slot(core, key, [])
    else
      waiting = Enum.reject(core.queue, &(&1.monitor_key == key))
      {%{core | queue: waiting, queue_size: length(waiting)}, []}
    end
  end

  defp remove_slot(core, key, effects) do
    {entry, slots} = Map.pop!(core.in_use, key)
    core = adjust_usage(%{core | in_use: slots}, entry, -1)
    serve_queue(core, effects)
  end

  @spec update_daemon_limit(t(), String.t(), pos_integer() | :infinity | nil) :: transition()
  def update_daemon_limit(core, daemon, limit) do
    limits = Map.put(core.daemon_limits, daemon, normalize_limit(limit))
    serve_queue(%{core | daemon_limits: limits}, [])
  end

  @doc "Replaces what the daemon can offer. A nil budget withdraws an expired report."
  @spec update_daemon_budget(t(), String.t(), Resources.amounts() | nil) :: transition()
  def update_daemon_budget(core, daemon, nil),
    do: {%{core | budgets: Map.delete(core.budgets, daemon)}, []}

  def update_daemon_budget(core, daemon, budget),
    do: serve_queue(%{core | budgets: Map.put(core.budgets, daemon, budget)}, [])

  @spec release_task_group(t(), String.t() | nil) :: transition()
  def release_task_group(core, group) do
    busy? =
      Enum.any?(core.in_use, fn {_slot, entry} -> entry.task_group_id == group end) or
        Enum.any?(core.queue, &(&1.task_group_id == group))

    if busy?,
      do: {core, []},
      else: {%{core | task_groups: Map.delete(core.task_groups, group)}, []}
  end

  # Within this pass each admission only consumes capacity. A waiter skipped
  # earlier therefore cannot become eligible before the next external event.
  defp serve_queue(core, effects) do
    {core, waiting, effects} =
      Enum.reduce(Enum.reverse(core.queue), {core, [], effects}, fn request,
                                                                    {core, waiting, reversed} ->
        if slot_available?(core, request) do
          {core, granted} = grant_slot(core, request)
          {core, waiting, Enum.reverse(granted, reversed)}
        else
          {core, [request | waiting], reversed}
        end
      end)

    {%{core | queue: waiting, queue_size: length(waiting)}, Enum.reverse(effects)}
  end

  defp grant_slot(core, request) do
    key = request.monitor_key
    entry = Map.delete(request, :from)
    slots = Map.put(core.in_use, key, entry)
    core = adjust_usage(%{core | in_use: slots}, request, 1)

    message =
      "[ExecutionPool] Admitted slot=#{key} daemon=#{inspect(request.daemon_id)} attempt=#{inspect(request.attempt_id)}"

    {core, [{:log, message}, reply(request.from, {:ok, key})]}
  end

  defp reply({:async, owner, ref}, result), do: {:notify, owner, ref, result}
  defp reply(from, result), do: {:reply, from, result}

  defp adjust_usage(core, request, delta) do
    %{
      core
      | in_use_by_daemon: adjust_counter(core.in_use_by_daemon, request.daemon_id, delta),
        in_use_by_scope:
          adjust_counter(core.in_use_by_scope, request.scope && request.scope.id, delta),
        reserved: adjust_reserved(core.reserved, request, delta)
    }
  end

  defp adjust_reserved(reserved, %{daemon_id: daemon, resources: resources}, _delta)
       when is_nil(daemon) or resources == %{},
       do: reserved

  defp adjust_reserved(reserved, %{daemon_id: daemon, resources: resources}, delta) do
    amounts =
      Enum.reduce(resources, Map.get(reserved, daemon, %{}), fn {name, amount}, amounts ->
        adjust_counter(amounts, name, delta * amount)
      end)

    if amounts == %{},
      do: Map.delete(reserved, daemon),
      else: Map.put(reserved, daemon, amounts)
  end

  defp adjust_counter(counts, nil, _delta), do: counts

  defp adjust_counter(counts, id, delta) do
    case Map.get(counts, id, 0) + delta do
      0 -> Map.delete(counts, id)
      n -> Map.put(counts, id, n)
    end
  end

  defp slot_available?(core, request) do
    daemon = request.daemon_id
    limit = core.daemon_limits[daemon]
    scope = request.scope

    (limit in [nil, :infinity] or Map.get(core.in_use_by_daemon, daemon, 0) < limit) and
      (is_nil(scope) or Map.get(core.in_use_by_scope, scope.id, 0) < scope.limit) and
      resources_available?(core, request)
  end

  # Like the daemon limit, a budget applies only once a daemon is known.
  defp resources_available?(_core, %{daemon_id: nil}), do: true

  defp resources_available?(core, %{daemon_id: daemon, resources: resources}) do
    reserved = Map.get(core.reserved, daemon, %{})
    budget = Map.get(core.budgets, daemon, %{})

    Resources.shortages(resources, reserved, budget) == []
  end

  @spec status(t()) :: map()
  def status(core) do
    per_daemon =
      Map.new(core.daemon_limits, fn {id, limit} ->
        count = Map.get(core.in_use_by_daemon, id, 0)
        available = if is_integer(limit), do: max(limit - count, 0), else: :infinity
        {id, %{daemon_id: id, in_use: count, configured: limit, available: available}}
      end)

    %{
      in_use_count: map_size(core.in_use),
      queue_length: core.queue_size,
      in_use_by_scope: core.in_use_by_scope,
      in_use_by_daemon: core.in_use_by_daemon,
      task_groups: core.task_groups,
      budgets: core.budgets,
      reserved: core.reserved,
      per_daemon: per_daemon
    }
  end

  defp normalize_limit(:infinity), do: :infinity
  defp normalize_limit(limit) when is_integer(limit) and limit > 0, do: limit
  defp normalize_limit(_), do: nil
end
