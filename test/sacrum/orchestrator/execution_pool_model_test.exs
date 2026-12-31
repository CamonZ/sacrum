defmodule Sacrum.Orchestrator.ExecutionPoolModelTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.ExecutionPool
  alias Sacrum.Orchestrator.ExecutionPool.Core

  @queue_limit 2

  property "pure transitions match an independent ledger of active owners and waiting callers" do
    check all(commands <- commands(), max_runs: 100) do
      run_sequence({:core, Core.new(max_queue_size: @queue_limit)}, commands)
    end
  end

  property "the monitored server implements the same admission contract" do
    check all(commands <- commands(), max_runs: 40) do
      run_server(commands)
    end
  end

  test "full queue preserves active slots, rejects overload, and still identifies duplicates" do
    trace = [
      {:request, "a", "g", nil, "x"},
      {:request, "b", "g", nil, "x"},
      {:request, "a", nil, nil, "y"},
      {:request, "a", nil, nil, nil},
      {:request, "a", nil, nil, "y"},
      {:request, "a", nil, nil, "z"},
      :unpin,
      {:limit, "a", 3},
      {:limit, "a", 1},
      {:release, 0}
    ]

    run_server(trace)
    run_sequence({:core, Core.new(max_queue_size: @queue_limit)}, trace)
  end

  test "first placement resolves collisions among previously unassigned waiters" do
    trace = [
      {:request, nil, nil, "s", nil},
      {:request, nil, "g", "s", "x"},
      {:request, nil, "g", "s", "x"},
      {:request, "a", "g", nil, "x"},
      :unpin,
      {:release, 0}
    ]

    run_server(trace)
    run_sequence({:core, Core.new(max_queue_size: @queue_limit)}, trace)
  end

  # The Atomic counterexample in formal/Reservations.tla, then a cancelled holder
  # whose slot is also released explicitly.
  test "competing reservations wait, survive expiry and are released once" do
    trace = [
      {:request, "a", nil, nil, "x", %{"memory_mib" => 2}},
      {:limit, "a", 3},
      {:budget, "a", %{"memory_mib" => 3, "cpu_cores" => 1}},
      {:request, "a", nil, nil, "y", %{"memory_mib" => 2}},
      {:budget, "a", nil},
      {:release, 0},
      {:budget, "a", %{"memory_mib" => 1, "cpu_cores" => 1}},
      {:budget, "a", %{"memory_mib" => 2, "cpu_cores" => 1}},
      {:down, 0}
    ]

    run_server(trace)
    run_sequence({:core, Core.new(max_queue_size: @queue_limit)}, trace)
  end

  defp run_server(commands) do
    pool = start_supervised!({ExecutionPool, name: nil, max_queue_size: @queue_limit})
    :ok = Sacrum.ExecutionPoolObserver.install(pool)
    workers = start_supervised!(Task.Supervisor)

    try do
      run_sequence({:server, pool, workers}, commands)
    after
      stop_supervised!(Task.Supervisor)
      stop_supervised!(ExecutionPool)
    end
  end

  defp commands do
    request =
      tuple(
        {constant(:request), member_of([nil, "a", "b"]), member_of([nil, "g"]),
         member_of([nil, "s"]), member_of([nil, "x", "y"]),
         member_of([%{}, %{"memory_mib" => 2}, %{"memory_mib" => 1, "cpu_cores" => 1}])}
      )

    other =
      one_of([
        tuple({member_of([:release, :down]), integer(0..10)}),
        tuple({constant(:limit), member_of(["a", "b"]), member_of([1, 2, 3, :infinity, nil])}),
        tuple({constant(:budget), member_of(["a", "b"]), one_of([constant(nil), budget()])}),
        constant(:unpin)
      ])

    list_of(frequency([{5, request}, {3, other}]), max_length: 45)
  end

  defp budget do
    gen all(memory <- integer(1..4), cpu <- integer(0..2)) do
      %{"memory_mib" => memory, "cpu_cores" => cpu}
    end
  end

  defp run_sequence(target, commands) do
    model = %{active: [], queue: [], pins: %{}, limits: %{}, budgets: %{}}
    driver = %{target: target, owners: %{}, slots: %{}, keys: %{}}

    {model, driver} =
      commands
      |> Enum.with_index(1)
      |> Enum.reduce({model, driver}, fn {cmd, id}, {model, driver} ->
        step(cmd, id, model, driver)
      end)

    # Release each original owner, including those promoted during the drain.
    {model, driver} =
      Enum.reduce(model.active ++ model.queue, {model, driver}, fn r, {m, d} ->
        step({:down_owner, r.id}, nil, m, d)
      end)

    {model, driver} = step(:unpin, nil, model, driver)
    assert %{active: [], queue: [], pins: %{}} = model
    assert status(driver.target).in_use_count == 0
  end

  defp step(cmd, id, model, driver) do
    cmd = resolve(cmd, model)
    {next, replies} = predict(cmd, id, model)
    driver = apply_command(driver, cmd, id, replies)
    assert status(driver.target) == expected_status(next)

    if match?({:server, _, _}, driver.target) do
      {:server, pool, _} = driver.target
      {:monitors, actual} = Process.info(pool, :monitors)
      owners = Enum.map(next.active ++ next.queue, &{:process, Map.fetch!(driver.owners, &1.id)})
      assert Enum.sort(actual) == Enum.sort(owners)
    end

    refute Enum.any?(next.queue, &eligible?(next, &1))
    if List.keymember?(replies, :grant, 1), do: assert_within_budget(driver, model, next)
    {next, driver}
  end

  # Independent of the model's own ledger: a grant never leaves a daemon over budget.
  defp assert_within_budget(driver, before, next) do
    %{reserved: reserved, budgets: budgets} = status(driver.target)

    for %{daemon: daemon, resources: resources} <- next.active -- before.active,
        daemon != nil,
        {name, _} <- resources do
      assert reserved[daemon][name] <= budgets[daemon][name]
    end
  end

  defp resolve({:request, daemon, group, scope, attempt}, _),
    do: {:request, daemon, group, scope, attempt, %{}}

  defp resolve({:release, n}, m), do: {:release_owner, pick(m.active, n)}
  defp resolve({:down, n}, m), do: {:down_owner, pick(m.queue ++ m.active, n)}
  defp resolve(cmd, _), do: cmd
  defp pick([], _), do: nil
  defp pick(rows, n), do: Enum.at(rows, rem(n, length(rows))).id

  defp predict({:request, daemon, group, scope, attempt, resources}, id, m) do
    daemon = Map.get(m.pins, group, daemon)
    pins = if group && daemon, do: Map.put(m.pins, group, daemon), else: m.pins
    queue = Enum.map(m.queue, fn r -> %{r | daemon: Map.get(pins, r.group, r.daemon)} end)
    limits = if daemon, do: Map.put_new(m.limits, daemon, 1), else: m.limits
    bound = %{m | pins: pins, limits: limits, queue: queue}

    r = %{
      id: id,
      daemon: daemon,
      group: group,
      scope: scope,
      attempt: attempt,
      resources: resources
    }

    {queue, resolved} = reconcile(queue, m.active)
    bound = %{bound | queue: queue}

    case admission(r, bound) do
      :overload -> {m, [{id, {:error, :pool_overloaded}}]}
      {next, replies} -> {next, resolved ++ replies}
    end
  end

  defp predict(:unpin, _, m) do
    busy = Enum.any?(m.active ++ m.queue, &(&1.group == "g"))
    {if(busy, do: m, else: %{m | pins: Map.delete(m.pins, "g")}), []}
  end

  defp predict({:limit, daemon, n}, _, m),
    do: promote(%{m | limits: Map.put(m.limits, daemon, n)})

  defp predict({:budget, daemon, nil}, _, m),
    do: {%{m | budgets: Map.delete(m.budgets, daemon)}, []}

  defp predict({:budget, daemon, budget}, _, m),
    do: promote(%{m | budgets: Map.put(m.budgets, daemon, budget)})

  defp predict({_removal, id}, _, m) do
    promote(%{
      m
      | active: Enum.reject(m.active, &(&1.id == id)),
        queue: Enum.reject(m.queue, &(&1.id == id))
    })
  end

  defp reconcile(queue, active) do
    Enum.reduce(queue, {[], []}, fn r, {waiting, replies} ->
      case duplicate(r, active, waiting) do
        nil -> {waiting ++ [r], replies}
        reply -> {waiting, [{r.id, reply} | replies]}
      end
    end)
  end

  defp admission(r, m) do
    cond do
      reply = duplicate(r, m.active, m.queue) -> {m, [{r.id, reply}]}
      eligible?(m, r) -> {%{m | active: [r | m.active]}, [{r.id, :grant}]}
      length(m.queue) == @queue_limit -> :overload
      true -> {%{m | queue: m.queue ++ [r]}, []}
    end
  end

  defp duplicate(r, active, queue) do
    same = fn prior ->
      r.daemon != nil and r.attempt != nil and prior.daemon == r.daemon and
        prior.attempt == r.attempt
    end

    cond do
      existing = Enum.find(active, same) -> {:same, existing.id}
      Enum.any?(queue, same) -> {:error, :duplicate_attempt}
      true -> nil
    end
  end

  defp promote(m) do
    case Enum.find(m.queue, &eligible?(m, &1)) do
      nil ->
        {m, []}

      r ->
        {m, rest} = promote(%{m | active: [r | m.active], queue: List.delete(m.queue, r)})
        {m, [{r.id, :grant} | rest]}
    end
  end

  defp eligible?(m, r) do
    (m.limits[r.daemon] in [nil, :infinity] or
       Enum.count(m.active, &(&1.daemon == r.daemon)) < m.limits[r.daemon]) and
      (is_nil(r.scope) or Enum.all?(m.active, &(&1.scope != r.scope))) and
      (is_nil(r.daemon) or
         Enum.all?(r.resources, fn {name, n} ->
           n + held(m, r.daemon, name) <= (m.budgets[r.daemon] || %{name => 0})[name]
         end))
  end

  defp held(m, daemon, name) do
    Enum.sum(for r <- m.active, r.daemon == daemon, do: Map.get(r.resources, name, 0))
  end

  defp expected_status(m) do
    counts = fn field ->
      m.active |> Enum.map(&Map.fetch!(&1, field)) |> Enum.reject(&is_nil/1) |> Enum.frequencies()
    end

    daemons = counts.(:daemon)

    per_daemon =
      Map.new(m.limits, fn {d, n} ->
        used = Map.get(daemons, d, 0)
        available = if n in [nil, :infinity], do: :infinity, else: max(0, n - used)
        {d, %{daemon_id: d, configured: n, in_use: used, available: available}}
      end)

    reserved =
      for d <- ["a", "b"],
          amounts =
            for(
              n <- ["memory_mib", "cpu_cores"],
              held(m, d, n) > 0,
              into: %{},
              do: {n, held(m, d, n)}
            ),
          amounts != %{},
          into: %{},
          do: {d, amounts}

    %{
      budgets: m.budgets,
      reserved: reserved,
      in_use_count: length(m.active),
      in_use_by_daemon: daemons,
      in_use_by_scope: counts.(:scope),
      queue_length: length(m.queue),
      task_groups: m.pins,
      per_daemon: per_daemon
    }
  end

  defp opts({:request, daemon, group, scope, attempt, resources}),
    do: [
      daemon_id: daemon,
      task_group_id: group,
      root_task_run_id: scope,
      max_concurrency: 1,
      daemon_max_concurrency: 1,
      attempt_id: attempt,
      resources: resources
    ]

  defp status({:core, c}), do: Core.status(c)
  defp status({:server, p, _}), do: ExecutionPool.pool_status(p)

  defp apply_command(%{target: {:core, c}} = d, cmd, id, expected) do
    {next, effects} =
      case cmd do
        {:request, _, _, _, _, _} ->
          target = if rem(id, 2) == 0, do: {:async, id, id}, else: id
          Core.request_slot(c, %{pid: id, opts: opts(cmd)}, target)

        {:limit, daemon, n} ->
          Core.update_daemon_limit(c, daemon, n)

        {:budget, daemon, budget} ->
          Core.update_daemon_budget(c, daemon, budget)

        {:release_owner, owner} ->
          slot = d.slots[owner]
          {released, effects} = Core.release_slot(c, slot)
          assert {^released, []} = Core.release_slot(released, slot)
          {released, effects}

        {:down_owner, nil} ->
          {c, []}

        {:down_owner, owner} ->
          Core.owner_down(c, Map.fetch!(d.keys, owner))

        :unpin ->
          Core.release_task_group(c, "g")
      end

    replies = for {:reply, caller, value} <- effects, do: {caller, value}

    replies =
      replies ++ for {:notify, caller, ref, value} <- effects, caller == ref, do: {caller, value}

    assert length(replies) == length(expected)
    monitors = for {:monitor, key, owner} <- effects, do: {owner, key}
    # Only a newly accepted request may establish a monitor. Promotion retains it.
    if match?({:request, _, _, _, _, _}, cmd) and
         List.keyfind(expected, id, 0) in [nil, {id, :grant}] do
      assert [{^id, _}] = monitors
    else
      assert monitors == []
    end

    d = %{d | target: {:core, next}, keys: Map.merge(d.keys, Map.new(monitors))}

    Enum.reduce(expected, d, fn {caller, prediction}, acc ->
      verify_reply(acc, caller, prediction, Map.fetch!(Map.new(replies), caller))
    end)
  end

  defp apply_command(%{target: {:server, pool, workers}} = d, cmd, id, expected) do
    d =
      case cmd do
        {:request, _, _, _, _, _} ->
          parent = self()

          {:ok, pid} =
            Task.Supervisor.start_child(workers, fn ->
              result = request_slot(pool, id, opts(cmd))
              send(parent, {:reply, self(), result})
              receive do: (:stop -> :ok)
            end)

          assert_receive {:pool_event, :request, ^pid}, 1000
          %{d | owners: Map.put(d.owners, id, pid)}

        {:down_owner, nil} ->
          d

        {:down_owner, owner} ->
          pid = Map.fetch!(d.owners, owner)
          Process.exit(pid, :kill)
          assert_receive {:pool_event, :down, ^pid}, 1000
          d

        {:release_owner, owner} ->
          slot = d.slots[owner]
          assert :ok = ExecutionPool.release_slot(pool, slot)
          assert :ok = ExecutionPool.release_slot(pool, slot)
          d

        {:limit, daemon, n} ->
          assert :ok = ExecutionPool.update_daemon_limit(pool, daemon, n)
          d

        {:budget, daemon, nil} ->
          Sacrum.ExecutionPoolObserver.expire_budget(pool, daemon)
          d

        {:budget, daemon, budget} ->
          assert :ok = ExecutionPool.update_daemon_budget(pool, daemon, budget)
          d

        :unpin ->
          assert :ok = ExecutionPool.release_task_group(pool, "g")
          d
      end

    Enum.reduce(expected, d, fn {caller, prediction}, acc ->
      pid = Map.fetch!(acc.owners, caller)
      assert_receive {:reply, ^pid, result}, 1000
      verify_reply(acc, caller, prediction, result)
    end)
  end

  # Mix both public protocols in the same queue. Even after promotion or
  # rebinding, each asynchronous answer must carry its original reference.
  defp request_slot(pool, id, opts) when rem(id, 2) == 0 do
    ref = ExecutionPool.request_slot_async(pool, self(), opts)
    receive do: ({:execution_slot, ^ref, result} -> result)
  end

  defp request_slot(pool, _id, opts),
    do: ExecutionPool.request_slot(pool, self(), :infinity, opts)

  defp verify_reply(d, caller, :grant, result) do
    assert {:ok, slot} = result
    refute slot in Map.values(d.slots)
    %{d | slots: Map.put(d.slots, caller, slot)}
  end

  defp verify_reply(d, _, {:same, owner}, result) do
    assert result == {:ok, Map.fetch!(d.slots, owner)}
    d
  end

  defp verify_reply(d, _, expected, actual) do
    assert expected == actual
    d
  end
end
