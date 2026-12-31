defmodule Sacrum.Orchestrator.ExecutionPoolTest do
  use ExUnit.Case, async: true

  alias Sacrum.Orchestrator.ExecutionPool

  setup do
    pool = start_supervised!({ExecutionPool, name: nil})
    :ok = Sacrum.ExecutionPoolObserver.install(pool)
    %{pool: pool}
  end

  defp start_worker(fun) do
    spec = Supervisor.child_spec({Task, fun}, id: make_ref())
    start_supervised(spec)
  end

  defp request_slot(pool, pid, timeout, opts \\ []) do
    ExecutionPool.request_slot(
      pool,
      pid,
      timeout,
      Keyword.merge([daemon_id: "test-daemon", daemon_max_concurrency: 5], opts)
    )
  end

  defp wait_for_queue(pool, expected) do
    if ExecutionPool.pool_status(pool).queue_length != expected do
      assert_receive {:pool_event, _, _}, 1000
      wait_for_queue(pool, expected)
    end
  end

  defp hold_slot do
    receive do
      :release -> :ok
    end
  end

  describe "request_slot/2 and release_slot/1" do
    test "releases slot and dequeues next request", %{pool: pool} do
      slots =
        Enum.map(1..5, fn _i ->
          {:ok, slot} = request_slot(pool, self(), :infinity)
          slot
        end)

      parent = self()

      {:ok, _waiter1_pid} =
        start_worker(fn ->
          {:ok, slot} = request_slot(pool, self(), 5000)
          send(parent, {:waiter1_received, slot})
          hold_slot()
        end)

      wait_for_queue(pool, 1)

      {:ok, _waiter2_pid} =
        start_worker(fn ->
          {:ok, slot} = request_slot(pool, self(), 5000)
          send(parent, {:waiter2_received, slot})
          hold_slot()
        end)

      wait_for_queue(pool, 2)

      status = ExecutionPool.pool_status(pool)
      assert status.queue_length == 2

      ExecutionPool.release_slot(pool, hd(slots))
      assert_receive {:waiter1_received, _slot}, 1000

      status = ExecutionPool.pool_status(pool)
      assert status.in_use_count == 5
      assert status.queue_length == 1

      Enum.each(tl(slots), &ExecutionPool.release_slot(pool, &1))
      assert_receive {:waiter2_received, _slot}, 1000
    end

    test "pins a task group to its first daemon", %{pool: pool} do
      task_group_id = Ecto.UUID.generate()

      {:ok, slot} =
        request_slot(pool, self(), :infinity,
          daemon_id: "daemon-a",
          daemon_max_concurrency: 1,
          task_group_id: task_group_id,
          attempt_id: "attempt-a"
        )

      :ok = ExecutionPool.release_slot(pool, slot)

      {:ok, second_slot} =
        request_slot(pool, self(), :infinity,
          daemon_id: "daemon-b",
          daemon_max_concurrency: 1,
          task_group_id: task_group_id,
          attempt_id: "attempt-b"
        )

      assert ExecutionPool.pool_status(pool).task_groups == %{task_group_id => "daemon-a"}
      assert ExecutionPool.pool_status(pool).per_daemon["daemon-a"].in_use == 1
      refute ExecutionPool.pool_status(pool).per_daemon["daemon-b"]

      :ok = ExecutionPool.release_slot(pool, second_slot)
      :ok = ExecutionPool.release_task_group(pool, task_group_id)
      assert ExecutionPool.pool_status(pool).task_groups == %{}
    end
  end

  test "simultaneous deaths of a holder and waiter preserve the next waiter's slot", %{pool: pool} do
    parent = self()

    start_owner = fn ->
      {:ok, owner} =
        start_worker(fn ->
          {:ok, slot} = request_slot(pool, self(), :infinity, daemon_max_concurrency: 1)
          send(parent, {:admitted, self(), slot})
          hold_slot()
        end)

      owner
    end

    holder = start_owner.()
    assert_receive {:admitted, ^holder, _}
    waiter = start_owner.()
    wait_for_queue(pool, 1)
    survivor = start_owner.()
    wait_for_queue(pool, 2)

    :sys.suspend(pool)

    try do
      refs = Enum.map([holder, waiter], &Process.monitor/1)
      Enum.each([holder, waiter], &Process.exit(&1, :kill))
      Enum.each(refs, fn ref -> assert_receive {:DOWN, ^ref, :process, _, :killed}, 1000 end)
    after
      :sys.resume(pool)
    end

    assert_receive {:admitted, ^survivor, slot}, 1000

    assert %{queue_length: 0, in_use_by_daemon: %{"test-daemon" => 1}} =
             ExecutionPool.pool_status(pool)

    assert :ok = ExecutionPool.release_slot(pool, slot)
    assert %{in_use_count: 0, in_use_by_daemon: %{}} = ExecutionPool.pool_status(pool)
  end

  test "logs unexpected messages and keeps serving requests", %{pool: pool} do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(pool, {:unexpected, "private payload"})
        assert %{in_use_count: 0} = ExecutionPool.pool_status(pool)
      end)

    assert log =~ "Unexpected"
    refute log =~ "private payload"
  end

  describe "daemon limit updates" do
    test "stale nil and old limits cannot loosen an updated cap or revoke active slots", %{
      pool: pool
    } do
      slots =
        Enum.map(1..2, fn _ ->
          {:ok, slot} = request_slot(pool, self(), :infinity, daemon_max_concurrency: 3)
          slot
        end)

      assert :ok = ExecutionPool.update_daemon_limit(pool, "test-daemon", 1)

      parent = self()

      Enum.each([nil, 3], fn stale_limit ->
        {:ok, _waiter} =
          start_worker(fn ->
            result =
              request_slot(pool, self(), :infinity,
                daemon_max_concurrency: stale_limit,
                attempt_id: Ecto.UUID.generate()
              )

            send(parent, {:stale_request_result, self(), result})

            receive do
              :release ->
                {:ok, slot_id} = result
                ExecutionPool.release_slot(pool, slot_id)
            end
          end)
      end)

      wait_for_queue(pool, 2)
      assert ExecutionPool.pool_status(pool).in_use_by_daemon == %{"test-daemon" => 2}
      assert ExecutionPool.pool_status(pool).per_daemon["test-daemon"].configured == 1
      refute_receive {:stale_request_result, _, _}, 50

      :ok = ExecutionPool.release_slot(pool, hd(slots))
      refute_receive {:stale_request_result, _, _}, 50

      :ok = ExecutionPool.release_slot(pool, List.last(slots))
      assert_receive {:stale_request_result, first_waiter, {:ok, first_slot}}, 1000
      assert ExecutionPool.pool_status(pool).in_use_by_daemon == %{"test-daemon" => 1}
      assert ExecutionPool.pool_status(pool).per_daemon["test-daemon"].configured == 1
      assert ExecutionPool.pool_status(pool).queue_length == 1

      :ok = ExecutionPool.release_slot(pool, first_slot)
      assert_receive {:stale_request_result, second_waiter, {:ok, second_slot}}, 1000

      send(first_waiter, :release)
      send(second_waiter, :release)
      assert :ok = ExecutionPool.release_slot(pool, second_slot)
      assert ExecutionPool.pool_status(pool).in_use_count == 0
    end
  end

  describe "root-scoped concurrency" do
    test "does not grant more slots than a root limit", %{pool: pool} do
      parent = self()
      root_id = Ecto.UUID.generate()
      opts = [root_task_run_id: root_id, max_concurrency: 1]

      {:ok, first_slot} = request_slot(pool, self(), :infinity, opts)

      {:ok, waiter} =
        start_worker(fn ->
          result = request_slot(pool, self(), :infinity, opts)
          send(parent, {:scoped_slot, result})

          receive do
            :release ->
              {:ok, slot_id} = result
              ExecutionPool.release_slot(pool, slot_id)
          end
        end)

      wait_for_queue(pool, 1)
      refute_receive {:scoped_slot, _}, 50

      :ok = ExecutionPool.release_slot(pool, first_slot)
      assert_receive {:scoped_slot, {:ok, _second_slot}}, 1000
      assert ExecutionPool.pool_status(pool).in_use_by_scope == %{root_id => 1}

      waiter_ref = Process.monitor(waiter)
      send(waiter, :release)
      assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, :normal}, 1000
      assert ExecutionPool.pool_status(pool).in_use_by_scope == %{}
    end

    test "serves an eligible root when an earlier scope is saturated", %{pool: pool} do
      parent = self()
      root_a = Ecto.UUID.generate()
      root_b = Ecto.UUID.generate()
      opts_a = [root_task_run_id: root_a, max_concurrency: 1]
      opts_b = [root_task_run_id: root_b, max_concurrency: 1]

      {:ok, root_a_slot} = request_slot(pool, self(), :infinity, opts_a)

      unscoped_slots =
        Enum.map(1..4, fn _ ->
          {:ok, slot} = request_slot(pool, self(), :infinity)
          slot
        end)

      {:ok, waiter_a} =
        start_worker(fn ->
          result = request_slot(pool, self(), :infinity, opts_a)
          send(parent, {:root_a_slot, result})
        end)

      wait_for_queue(pool, 1)

      {:ok, waiter_b} =
        start_worker(fn ->
          result = request_slot(pool, self(), :infinity, opts_b)
          send(parent, {:root_b_slot, result})

          receive do
            :release ->
              {:ok, slot_id} = result
              ExecutionPool.release_slot(pool, slot_id)
          end
        end)

      wait_for_queue(pool, 2)
      :ok = ExecutionPool.release_slot(pool, hd(unscoped_slots))

      assert_receive {:root_b_slot, {:ok, _slot}}, 1000
      refute_receive {:root_a_slot, _}, 50

      waiter_b_ref = Process.monitor(waiter_b)
      send(waiter_b, :release)
      assert_receive {:DOWN, ^waiter_b_ref, :process, ^waiter_b, :normal}, 1000

      Process.exit(waiter_a, :kill)
      Enum.each([root_a_slot | tl(unscoped_slots)], &ExecutionPool.release_slot(pool, &1))
    end

    test "a root id without a limit does not create a scope reservation", %{pool: pool} do
      opts = [root_task_run_id: Ecto.UUID.generate(), max_concurrency: nil]
      {:ok, slot} = request_slot(pool, self(), :infinity, opts)

      assert ExecutionPool.pool_status(pool).in_use_by_scope == %{}
      assert :ok = ExecutionPool.release_slot(pool, slot)
    end
  end

  describe "concurrent execution" do
    test "multiple processes can request and release slots concurrently", %{pool: pool} do
      processes =
        Enum.map(1..10, fn _i ->
          Task.async(fn ->
            {:ok, slot} = request_slot(pool, self(), :infinity)
            ExecutionPool.release_slot(pool, slot)
            :ok
          end)
        end)

      results = Task.await_many(processes, 30_000)
      assert Enum.all?(results, &(&1 == :ok))

      status = ExecutionPool.pool_status(pool)
      assert status.in_use_count == 0
      assert status.queue_length == 0
    end
  end

  describe "resource budgets" do
    test "an unrefreshed budget expires, so waiters need a new report" do
      pool = start_supervised!({ExecutionPool, name: nil, budget_ttl_ms: 20}, id: :expiring)
      :ok = ExecutionPool.update_daemon_budget(pool, "d", %{"memory_mib" => 4})
      wait_for_expiry(pool, "d", 200)

      opts = [daemon_id: "d", resources: %{"memory_mib" => 4}]
      ref = ExecutionPool.request_slot_async(pool, self(), opts)
      assert ExecutionPool.pool_status(pool).queue_length == 1

      :ok = ExecutionPool.update_daemon_budget(pool, "d", %{"memory_mib" => 4})
      assert_receive {:execution_slot, ^ref, {:ok, _}}
    end

    test "the timer of a replaced report cannot expire its successor", %{pool: pool} do
      :ok = ExecutionPool.update_daemon_budget(pool, "d", %{"memory_mib" => 1})
      %{budget_timers: %{"d" => replaced}} = :sys.get_state(pool)
      :ok = ExecutionPool.update_daemon_budget(pool, "d", %{"memory_mib" => 2})

      send(pool, {:timeout, replaced, {:budget_expired, "d"}})
      assert ExecutionPool.pool_status(pool).budgets == %{"d" => %{"memory_mib" => 2}}
    end

    defp wait_for_expiry(pool, daemon, tries) when tries > 0 do
      if is_map_key(ExecutionPool.pool_status(pool).budgets, daemon) do
        Process.sleep(5)
        wait_for_expiry(pool, daemon, tries - 1)
      end
    end
  end
end
