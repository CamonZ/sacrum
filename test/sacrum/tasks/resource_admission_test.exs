defmodule Sacrum.Tasks.ResourceAdmissionTest do
  use Sacrum.DataCase, async: false
  use ExUnitProperties

  import Phoenix.ChannelTest
  import Sacrum.OrchestratorFixtures
  @endpoint SacrumWeb.Endpoint

  alias Sacrum.{Accounts, DaemonConnectionRegistry, ExecutionPoolObserver, Repo}
  alias Sacrum.Orchestrator.{ExecutionDispatcher, ExecutionPool}
  alias Sacrum.Orchestrator.TaskRuns.Root
  alias Sacrum.Repo.ProjectLocations
  alias Sacrum.Repo.Schemas.{DaemonReport, ProjectLocation}
  alias Sacrum.Tasks.Placement

  setup do
    user = create_user()
    project = create_project(user)
    {:ok, project} = Accounts.Projects.update(project, %{require_capabilities: true})
    %{user: user, project: project}
  end

  defp enroll(ctx) do
    {:ok, daemon, token} = Accounts.Daemons.create(ctx.user.id)

    {:ok, daemon, pair} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: Ecto.UUID.generate())

    {:ok, %{credential: credential}} =
      Repo.Daemons.authenticate_access(daemon.id, pair.access_token)

    {:ok, row} = ProjectLocations.set(ctx.user.id, ctx.project.id, daemon.location_id, true)

    {:ok, _} =
      ProjectLocations.observe(daemon, ctx.project.id, row.generation, %{
        ready: true,
        revision: String.duplicate("a", 40),
        sequence: 1
      })

    %{daemon: daemon, id: daemon.id, credential_id: credential.id, token: pair.access_token}
  end

  defp online(ctx, location, facts \\ %{}) do
    facts = Map.merge(%{os: "linux", tools: %{}, age: 0}, facts)

    {:ok, report} =
      DaemonReport.parse(%{
        "os" => facts.os,
        "capabilities" => %{"tools" => facts.tools, "providers" => %{"openai" => true}}
      })

    now = DateTime.add(DateTime.utc_now(), -facts.age)

    DaemonConnectionRegistry.unregister(location.id)

    :ok =
      DaemonConnectionRegistry.register(location.id, %{
        user_id: ctx.user.id,
        credential_id: location.credential_id,
        metrics: DaemonReport.merge_metrics(report, nil, false, now)
      })
  end

  defp task(ctx, requirements, attrs \\ %{}) do
    {:ok, task} =
      Accounts.Tasks.insert(
        ctx.user.id,
        ctx.project.id,
        Map.merge(%{title: "Build", placement_requirements: requirements}, attrs)
      )

    task
  end

  defp budget(location, memory),
    do: ExecutionPool.update_daemon_budget(location.id, %{"memory_mib" => memory})

  defp reasons(task), do: for(row <- Placement.explain(task), do: {row.daemon.id, row.reason})

  describe "ranking" do
    property "selection and its explanation agree with an independent oracle", ctx do
      fleet = Enum.sort_by(for(_ <- 1..3, do: enroll(ctx)), & &1.id)

      check all(
              facts <- list_of(facts(), length: 3),
              wanted <- list_of(member_of(["tool:git", "tool:xcode"]), max_length: 1),
              memory <- member_of([nil, 1, 3]),
              pin <- member_of([nil, nil, 0, 1, 2]),
              max_runs: 150
            ) do
        rows = Enum.zip(fleet, facts)
        slots = Enum.flat_map(rows, fn {location, facts} -> arrange(ctx, location, facts) end)
        requirements = if memory, do: ["memory_mib:#{memory}" | wanted], else: wanted
        pinned = pin && Enum.at(fleet, pin).daemon.location_id
        task = task(ctx, requirements, %{pinned_location_id: pinned})

        candidates = if pin, do: [Enum.at(rows, pin)], else: rows
        expected = oracle(candidates, wanted, memory)
        assert reasons(task) == expected

        case Placement.select_connected_daemon(task) do
          {:ok, daemon} ->
            assert {daemon.id, nil} == Enum.find(expected, &match?({_, nil}, &1))

          {:error, reason} ->
            assert reason == expected |> List.first() |> elem(1)
            refute List.keymember?(expected, nil, 1)
        end

        Enum.each(slots, &ExecutionPool.release_slot/1)
      end
    end

    defp facts do
      gen all(
            connected <- frequency([{4, constant(true)}, {1, constant(false)}]),
            ready <- frequency([{5, constant(true)}, {1, constant(false)}]),
            age <- frequency([{5, constant(0)}, {1, constant(100)}]),
            os <- member_of(["linux", "macos"]),
            git <- member_of([true, true, :missing, false]),
            limit <- member_of([nil, 1, 2]),
            used <- integer(0..2),
            memory <- member_of([:expired, 2, 4, 6])
          ) do
        %{
          connected: connected,
          ready: ready,
          age: age,
          os: os,
          git: git,
          limit: limit,
          used: used,
          memory: memory
        }
      end
    end

    # Every daemon claims Xcode, so only the operating system can rule it out.
    defp arrange(ctx, location, facts) do
      git = if facts.git == :missing, do: %{}, else: %{"git" => facts.git}
      online(ctx, location, %{os: facts.os, age: facts.age, tools: Map.put(git, "xcode", true)})
      unless facts.connected, do: DaemonConnectionRegistry.unregister(location.id)

      Repo.update_all(
        from(m in ProjectLocation, where: m.location_id == ^location.daemon.location_id),
        set: [ready: facts.ready]
      )

      {:ok, _} = Accounts.Daemons.clear_max_concurrency(ctx.user.id, location.id)
      :ok = budget(location, 100)

      slots =
        for _ <- 1..facts.used//1 do
          opts = [daemon_id: location.id, resources: %{"memory_mib" => 1}]
          {:ok, slot} = ExecutionPool.request_slot(self(), 1000, opts)
          slot
        end

      if facts.limit,
        do: Accounts.Daemons.set_max_concurrency(ctx.user.id, location.id, facts.limit)

      if facts.memory == :expired,
        do: ExecutionPoolObserver.expire_budget(ExecutionPool, location.id),
        else: budget(location, facts.memory)

      slots
    end

    defp oracle(rows, wanted, memory) do
      {connected, offline} = Enum.split_with(rows, fn {_, facts} -> facts.connected end)
      ready = Enum.filter(connected, fn {_, facts} -> facts.ready end)
      # Insertion by ascending load keeps the fleet's ID order within each load.
      ranked = for load <- 0..2, {_, %{used: ^load}} = row <- ready, do: row
      unready = for load <- 0..2, {_, %{used: ^load}} = row <- connected -- ready, do: row

      for({location, facts} <- ranked, do: {location.id, verdict(facts, wanted, memory)}) ++
        for({location, _} <- unready, do: {location.id, :checkout_not_ready}) ++
        for {location, _} <- offline, do: {location.id, :daemon_unavailable}
    end

    defp verdict(%{age: 100}, _, _), do: :location_offline
    defp verdict(%{os: "linux"}, ["tool:xcode"], _), do: :missing_capability
    defp verdict(%{git: git}, ["tool:git"], _) when git != true, do: :missing_capability
    defp verdict(%{git: false}, _, _), do: :location_degraded

    defp verdict(%{limit: n, used: used}, _, _) when n != nil and used >= n,
      do: :location_saturated

    defp verdict(_, _, nil), do: nil
    defp verdict(%{memory: :expired}, _, _), do: :resources_unknown

    defp verdict(%{memory: n, used: used}, _, want) when used + want > n,
      do: :insufficient_resources

    defp verdict(_, _, _), do: nil

    test "an assigned workspace stays with its owner while another location is free", ctx do
      [owner, other] = for _ <- 1..2, do: enroll(ctx)
      for location <- [owner, other], do: online(ctx, location)
      budget(owner, 1)
      budget(other, 8)

      task = task(ctx, ["memory_mib:4"], %{workspace: %{daemon_id: owner.id}})
      assert reasons(task) == [{owner.id, :insufficient_resources}]
      assert {:error, :insufficient_resources} = Root.get_or_create(task)
      assert Repo.reload!(task).workspace.daemon_id == owner.id
    end

    test "projects without capability admission ignore resource requests", ctx do
      {:ok, _} = Accounts.Projects.update(ctx.project, %{require_capabilities: false})
      location = enroll(ctx)
      online(ctx, location)
      task = task(ctx, ["memory_mib:4"])

      assert Placement.reservation(task) == %{}
      assert reasons(task) == [{location.id, nil}]
      assert {:ok, %{actual_daemon_id: id}} = Root.get_or_create(task)
      assert id == location.id
    end
  end

  describe "requests" do
    test "malformed and repeated amounts are rejected on the task", ctx do
      for requirements <- [
            ["cpu_cores:0"],
            ["cpu_cores"],
            ["memory_mib:4gb"],
            ["disk_mib:-1"],
            ["accelerator:cuda"],
            ["accelerator::1"],
            ["cpu_cores:1", " CPU_CORES:2"]
          ] do
        attrs = %{title: "Bad", placement_requirements: requirements}

        assert {:error, %Ecto.Changeset{errors: [placement_requirements: _]}} =
                 Accounts.Tasks.insert(ctx.user.id, ctx.project.id, attrs)
      end

      assert %{placement_requirements: [_, _]} = task(ctx, ["accelerator:cuda:1", "git"])
    end
  end

  describe "dispatch" do
    setup ctx do
      location = enroll(ctx)
      online(ctx, location)
      workflow = create_workflow(ctx.user, ctx.project)
      step = create_step(ctx.user, workflow, %{})
      {:ok, workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})
      SacrumWeb.Endpoint.subscribe("daemon:" <> location.id)
      %{location: location, workflow: workflow, step: step}
    end

    defp runnable(ctx) do
      task = task(ctx, ["memory_mib:4"], %{workspace: %{daemon_id: ctx.location.id}})
      {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, ctx.workflow)
      {:ok, run} = Root.get_or_create(task)
      {task, run}
    end

    test "competing runs dispatch one at a time and cancellation admits the next", ctx do
      budget(ctx.location, 7)
      {first, first_run} = runnable(ctx)
      {second, second_run} = runnable(ctx)

      # Both passed the queue check. Only the pool decides who holds the memory.
      winner = start_orchestrator(first, ctx.user, task_run_id: first_run.id)
      await_dispatch(first, winner)

      assert {:error, :insufficient_resources} =
               Sacrum.Orchestrator.TaskRunPlacement.resolve_admission_options(second, second_run)

      budget(ctx.location, 8)
      waiter = start_orchestrator(second, ctx.user, task_run_id: second_run.id)
      await_dispatch(second, waiter)
      assert reserved(ctx) == 8

      assert {:ok, :stopped} = Sacrum.Orchestrator.stop_run(first_run.id)
      wait_for_registry_clear(first.id)
      assert reserved(ctx) == 4
      assert {:ok, :stopped} = Sacrum.Orchestrator.stop_run(second_run.id)
      wait_for_registry_clear(second.id)
      assert reserved(ctx) == nil
    end

    test "a repeated release returns only its own reservation", ctx do
      budget(ctx.location, 8)
      {task, run} = runnable(ctx)
      opts = [daemon_id: ctx.location.id, resources: %{"memory_mib" => 4}]
      {:ok, slot} = ExecutionPool.request_slot(self(), 1000, opts)
      pid = start_orchestrator(task, ctx.user, task_run_id: run.id)
      await_dispatch(task, pid)
      assert reserved(ctx) == 8

      for _ <- 1..2 do
        :ok = ExecutionPool.release_slot(slot)
        assert reserved(ctx) == 4
      end
    end

    # The Recheck counterexample in formal/Reservations.tla.
    test "a budget lost after the grant leaves the run queued without an execution", ctx do
      budget(ctx.location, 8)
      {task, run} = runnable(ctx)
      opts = [daemon_id: ctx.location.id, resources: Placement.reservation(task)]
      {:ok, slot} = ExecutionPool.request_slot(self(), 1000, opts)
      {:ok, other} = ExecutionPool.request_slot(self(), 1000, opts)
      task = Repo.Tasks.preload_for_rendering(Repo.reload!(task))
      reserve = fn -> ExecutionDispatcher.reserve(task, ctx.step, run, nil, slot_id: slot) end

      for withdraw <- [
            fn -> budget(ctx.location, 7) end,
            fn -> ExecutionPoolObserver.expire_budget(ExecutionPool, ctx.location.id) end
          ] do
        withdraw.()
        assert {:error, :stale_dispatch} = reserve.()
        assert Repo.reload!(run).status == :queued
        assert executions_for_task(task.id) == []
      end

      budget(ctx.location, 8)
      assert {:ok, :dispatch, _} = reserve.()
      for id <- [slot, other], do: ExecutionPool.release_slot(id)
    end

    defp reserved(ctx), do: ExecutionPool.pool_status().reserved[ctx.location.id]["memory_mib"]
  end

  test "channel reports set the budget and the owner can read the decision", ctx do
    location = enroll(ctx)
    task = task(ctx, ["memory_mib:4", "accelerator:cuda:1"])

    {:ok, socket} =
      connect(SacrumWeb.UserSocket, %{
        "daemon_id" => location.id,
        "access_token" => location.token
      })

    {:ok, _, channel} = subscribe_and_join(socket, "daemon:" <> location.id)

    resources = %{
      "version" => 1,
      "cpu_cores" => 4,
      "available_memory_mib" => 8,
      "free_disk_mib" => 100
    }

    capabilities = %{"providers" => %{"openai" => true}}

    assert_reply push(channel, "report", %{"os" => "linux", "capabilities" => capabilities}), :ok

    assert decisions(ctx.user, task) == [
             decision(location, "resources_unknown", ["accelerator:cuda", "memory_mib"])
           ]

    assert_reply push(channel, "heartbeat", %{"resources" => resources}), :ok

    assert decisions(ctx.user, task) == [
             decision(location, "insufficient_resources", ["accelerator:cuda"])
           ]

    resources = Map.put(resources, "accelerators", %{"cuda" => 1})
    assert_reply push(channel, "heartbeat", %{"resources" => resources}), :ok
    assert_reply push(channel, "heartbeat", %{}), :ok

    assert_reply push(channel, "heartbeat", %{"resources" => %{"version" => 9}}),
                 :error,
                 %{reason: "invalid_report"}

    assert decisions(ctx.user, task) == [decision(location, nil, [])]

    stranger = create_user()
    assert decisions(stranger, task) == nil
  end

  defp decision(location, reason, unmet) do
    %{
      "daemonId" => location.id,
      "locationId" => location.daemon.location_id,
      "reason" => reason,
      "unmet" => unmet
    }
  end

  defp decisions(user, task) do
    query = ~s({ placementDecisions(taskId: "#{task.id}"\) { daemonId locationId reason unmet } })
    {:ok, result} = Absinthe.run(query, SacrumWeb.Graphql.Schema, context: %{current_user: user})
    result[:data]["placementDecisions"]
  end
end
