defmodule Sacrum.Orchestrator.ExecutionPoolTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.ExecutionPool

  setup do
    pool = start_supervised!({ExecutionPool, name: nil})
    # A queued GenServer call has no reply until a slot is available. Observe its
    # arrival, then use a synchronous public status call as the processing barrier.
    :ok = :sys.install(pool, {&notify_pool_event/3, self()})
    %{pool: pool}
  end

  defp notify_pool_event(test, {:in, {:"$gen_call", _, {:request_slot, _, _}}}, _state) do
    send(test, :pool_changed)
    test
  end

  defp notify_pool_event(test, {:in, {:DOWN, _, :process, _, _}}, _state) do
    send(test, :pool_changed)
    test
  end

  defp notify_pool_event(test, _event, _state), do: test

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
      assert_receive :pool_changed, 1000
      wait_for_queue(pool, expected)
    end
  end

  defp hold_slot do
    receive do
      :release -> :ok
    end
  end

  describe "request_slot/2 and release_slot/1" do
    test "grants slots up to the daemon limit", %{pool: pool} do
      slots =
        Enum.map(1..5, fn _i ->
          {:ok, slot} = request_slot(pool, self(), :infinity)
          slot
        end)

      assert length(Enum.uniq(slots)) == 5

      status = ExecutionPool.pool_status(pool)
      assert status.in_use_count == 5
      assert status.per_daemon["test-daemon"].available == 0

      Enum.each(slots, &ExecutionPool.release_slot(pool, &1))
    end

    test "queues requests when all slots are in use", %{pool: pool} do
      parent = self()

      slots =
        Enum.map(1..5, fn _i ->
          {:ok, slot} = request_slot(pool, self(), :infinity)
          slot
        end)

      {:ok, _waiter_pid} =
        start_worker(fn ->
          {:ok, slot} = request_slot(pool, self(), 5000)
          send(parent, {:slot_received, slot})
          hold_slot()
        end)

      wait_for_queue(pool, 1)

      status = ExecutionPool.pool_status(pool)
      assert status.queue_length == 1

      ExecutionPool.release_slot(pool, hd(slots))
      assert_receive {:slot_received, _slot}, 1000

      Enum.each(tl(slots), &ExecutionPool.release_slot(pool, &1))
    end

    test "cancels a queued request without consuming a slot", %{pool: pool} do
      parent = self()

      slots =
        Enum.map(1..5, fn _i ->
          {:ok, slot} = request_slot(pool, self(), :infinity)
          slot
        end)

      {:ok, waiter} =
        start_worker(fn ->
          result = request_slot(pool, self(), :infinity)
          send(parent, {:cancelled_request, result})
        end)

      waiter_ref = Process.monitor(waiter)

      wait_for_queue(pool, 1)

      assert :ok = ExecutionPool.cancel_request(pool, waiter)
      assert_receive {:cancelled_request, {:error, :cancelled}}, 1000
      assert ExecutionPool.pool_status(pool).queue_length == 0
      assert ExecutionPool.pool_status(pool).in_use_count == 5

      assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, _reason}, 1000

      Enum.each(slots, &ExecutionPool.release_slot(pool, &1))
    end

    test "removes a queued request when its owner exits", %{pool: pool} do
      slots =
        Enum.map(1..5, fn _i ->
          {:ok, slot} = request_slot(pool, self(), :infinity)
          slot
        end)

      {:ok, waiter} =
        start_worker(fn ->
          _ = request_slot(pool, self(), :infinity)
        end)

      wait_for_queue(pool, 1)

      waiter_ref = Process.monitor(waiter)
      Process.exit(waiter, :kill)
      assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, :killed}, 1000
      wait_for_queue(pool, 0)
      assert ExecutionPool.pool_status(pool).in_use_count == 5

      Enum.each(slots, &ExecutionPool.release_slot(pool, &1))
    end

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

    test "auto-releases slot when monitored process dies", %{pool: pool} do
      slots =
        Enum.map(1..4, fn _i ->
          {:ok, slot} = request_slot(pool, self(), :infinity)
          slot
        end)

      parent = self()

      {:ok, holder_pid} =
        start_worker(fn ->
          {:ok, slot} = request_slot(pool, self(), 5000)
          send(parent, {:holder_got_slot, slot})
          hold_slot()
        end)

      assert_receive {:holder_got_slot, _slot}, 1000
      assert ExecutionPool.pool_status(pool).in_use_count == 5

      {:ok, _waiter_pid} =
        start_worker(fn ->
          {:ok, slot} = request_slot(pool, self(), 5000)
          send(parent, {:waiter_received, slot})
          hold_slot()
        end)

      wait_for_queue(pool, 1)
      assert ExecutionPool.pool_status(pool).queue_length == 1

      Process.exit(holder_pid, :kill)
      assert_receive {:waiter_received, _slot}, 1000

      Enum.each(slots, &ExecutionPool.release_slot(pool, &1))
    end

    property "active slots and available capacity follow acquisitions and idempotent releases", %{
      pool: pool
    } do
      check all(
              commands <- list_of(member_of([:acquire, :release, :release_twice]), min_length: 1)
            ) do
        active =
          Enum.reduce(commands, [], fn command, slots ->
            slots =
              case {command, slots} do
                {:acquire, slots} when length(slots) < 5 ->
                  {:ok, slot} = request_slot(pool, self(), 1000)
                  refute slot in slots
                  [slot | slots]

                {release, [slot | rest]} when release in [:release, :release_twice] ->
                  :ok = ExecutionPool.release_slot(pool, slot)
                  if release == :release_twice, do: ExecutionPool.release_slot(pool, slot)
                  rest

                _ ->
                  slots
              end

            status = ExecutionPool.pool_status(pool)
            assert status.in_use_count == length(slots)
            assert status.queue_length == 0

            if daemon = status.per_daemon["test-daemon"],
              do: assert(daemon.available == 5 - length(slots))

            slots
          end)

        Enum.each(active, &ExecutionPool.release_slot(pool, &1))
      end
    end

    test "ignores release of a missing slot", %{pool: pool} do
      assert :ok = ExecutionPool.release_slot(nil)
      assert :ok = ExecutionPool.release_slot(pool, nil)
      assert ExecutionPool.pool_status(pool).in_use_count == 0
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

  describe "pool_status/0" do
    test "returns accurate pool status", %{pool: pool} do
      {:ok, slot} = request_slot(pool, self(), :infinity)

      status = ExecutionPool.pool_status(pool)

      assert status.in_use_count == 1
      assert status.per_daemon["test-daemon"].available == 4
      assert status.queue_length == 0

      ExecutionPool.release_slot(pool, slot)
    end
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

    test "monitor cleanup releases a scoped slot and wakes its queue", %{pool: pool} do
      parent = self()
      root_id = Ecto.UUID.generate()
      opts = [root_task_run_id: root_id, max_concurrency: 1]

      {:ok, holder} =
        start_worker(fn ->
          {:ok, slot} = request_slot(pool, self(), :infinity, opts)
          send(parent, {:holder_slot, slot})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:holder_slot, _slot}, 1000

      {:ok, waiter} =
        start_worker(fn ->
          result = request_slot(pool, self(), :infinity, opts)
          send(parent, {:waiter_slot, result})

          receive do
            :release ->
              {:ok, slot_id} = result
              ExecutionPool.release_slot(pool, slot_id)
          end
        end)

      wait_for_queue(pool, 1)
      Process.exit(holder, :kill)

      assert_receive {:waiter_slot, {:ok, _slot}}, 1000
      assert ExecutionPool.pool_status(pool).in_use_by_scope == %{root_id => 1}

      waiter_ref = Process.monitor(waiter)
      send(waiter, :release)
      assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, :normal}, 1000
      assert ExecutionPool.pool_status(pool).in_use_by_scope == %{}
    end

    test "scoped release is idempotent", %{pool: pool} do
      opts = [root_task_run_id: Ecto.UUID.generate(), max_concurrency: 1]
      {:ok, slot} = request_slot(pool, self(), :infinity, opts)

      assert :ok = ExecutionPool.release_slot(pool, slot)
      assert :ok = ExecutionPool.release_slot(pool, slot)
      assert ExecutionPool.pool_status(pool).in_use_by_scope == %{}

      {:ok, replacement} = request_slot(pool, self(), :infinity, opts)
      assert :ok = ExecutionPool.release_slot(pool, replacement)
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
end
