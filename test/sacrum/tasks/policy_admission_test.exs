defmodule Sacrum.Tasks.PolicyAdmissionTest do
  @moduledoc "Placement policies from preview through admission to delivery on a mixed fleet."
  use Sacrum.DataCase, async: false
  use ExUnitProperties

  import Sacrum.OrchestratorFixtures, except: [create_task: 3]

  alias Sacrum.{Accounts, DaemonConnectionRegistry}
  alias Sacrum.Orchestrator.{ExecutionDispatcher, ExecutionPool, Scheduler, TaskRunPlacement}
  alias Sacrum.Orchestrator.TaskRuns.Root
  alias Sacrum.Repo.ProjectLocations
  alias Sacrum.Repo.Schemas.{DaemonReport, PlacementPolicy, RepositoryCheckout}
  alias Sacrum.Tasks.Placement

  @docker %{"kind" => "service", "name" => "docker", "status" => "ready"}
  @rust %{"kind" => "tool", "name" => "rust", "status" => "ready", "version" => "1.90.0"}

  setup do
    user = create_user()
    {:ok, project} = Accounts.Projects.update(create_project(user), %{require_capabilities: true})
    ctx = %{user: user, project: project}

    # Linux sorts first, so only eligibility or load can select the Mac.
    [linux, mac] = Enum.sort_by([enroll(ctx), enroll(ctx)], & &1.id)
    ctx = Map.merge(ctx, %{linux: linux, mac: mac})

    [market, gateway] = for name <- ~w(market_processor trade_gateway), do: declare(ctx, name)
    ctx = Map.merge(ctx, %{market: market, gateway: gateway})

    inventory(ctx, mac, [market, gateway])
    inventory(ctx, linux, [market])
    online(ctx, mac, "macos", [@docker, @rust])
    online(ctx, linux, "linux", [@docker, @rust])
    ctx
  end

  describe "repositories" do
    test "both machines take market_processor work and only the Mac takes its sibling", ctx do
      defaults(ctx, repository_ids: [ctx.market.id])

      assert decisions(task(ctx)) == [{ctx.linux.id, nil, []}, {ctx.mac.id, nil, []}]

      sibling = task(ctx, repository_ids: [ctx.gateway.id])
      unmet = ["repository:trade_gateway (absent)"]

      assert decisions(sibling) ==
               [{ctx.linux.id, :placement_policy_unmet, unmet}, {ctx.mac.id, nil, []}]

      assert {:ok, %{actual_daemon_id: owner}} = Root.get_or_create(sibling)
      assert owner == ctx.mac.id
    end

    test "a declared repository that no policy lists is not required", ctx do
      declare(ctx, "unlisted")
      assert [{_, nil, []}, {_, nil, []}] = decisions(task(ctx, repository_ids: [ctx.market.id]))
    end

    test "a pin never falls back to the machine that has the repository", ctx do
      pinned = task(ctx, [repository_ids: [ctx.gateway.id]], ctx.linux.location_id)

      assert rejected(pinned, ctx.linux) ==
               {:placement_policy_unmet, ["repository:trade_gateway (absent)"]}

      assert {:error, {:placement_policy_unmet, _}} = Root.get_or_create(pinned)
      assert Repo.reload!(pinned).workspace == nil
    end

    test "expired, unfinished and never reported checkouts are not ready", ctx do
      task = task(ctx, [repository_ids: [ctx.gateway.id]], ctx.mac.location_id)

      for {changes, problem} <- [
            {[expires_at: DateTime.add(DateTime.utc_now(), -1)], "stale"},
            {[expires_at: DateTime.add(DateTime.utc_now(), 60), ready: false], "not_ready"},
            {[ready: nil], "unknown"}
          ] do
        Repo.update_all(
          from(c in RepositoryCheckout,
            where: c.repository_id == ^ctx.gateway.id and c.location_id == ^ctx.mac.location_id
          ),
          set: changes
        )

        assert rejected(task, ctx.mac) ==
                 {:placement_policy_unmet, ["repository:trade_gateway (#{problem})"]}
      end

      undiscovered = declare(ctx, "new")
      unseen = task(ctx, [repository_ids: [undiscovered.id]], ctx.linux.location_id)
      expire_absence()

      assert rejected(unseen, ctx.linux) ==
               {:placement_policy_unmet, ["repository:new (unknown)"]}
    end
  end

  describe "the same reason in preview and admission" do
    setup ctx do
      defaults(ctx, requirements: [[service("docker")], [tool("rust", "1.85", "2")]])
      %{task: task(ctx, [], ctx.mac.location_id)}
    end

    test "an eligible machine has no reason", ctx do
      assert [{_, nil, []}] = decisions(ctx.task)
      assert {:ok, _} = Placement.execution_daemon(ctx.task, ctx.mac.id)
    end

    test "a stale report", ctx do
      online(ctx, ctx.mac, "macos", [@docker, @rust], age: 60, ttl: 30)

      assert rejected(ctx.task, ctx.mac) ==
               {:placement_policy_unmet,
                ["service:docker (stale)", "tool:rust >=1.85 <2 (stale)"]}
    end

    test "a stopped service, although its client is installed", ctx do
      client = %{@docker | "kind" => "tool"}
      online(ctx, ctx.mac, "macos", [client, %{@docker | "status" => "unavailable"}, @rust])

      assert rejected(ctx.task, ctx.mac) ==
               {:placement_policy_unmet, ["service:docker (unavailable)"]}
    end

    test "a version outside the range or not reported", ctx do
      for {version, found} <- [
            {"1.79", "found 1.79"},
            {"2.0", "found 2.0"},
            {nil, "version unknown"}
          ] do
        online(ctx, ctx.mac, "macos", [@docker, %{@rust | "version" => version}])

        assert rejected(ctx.task, ctx.mac) ==
                 {:placement_policy_unmet, ["tool:rust >=1.85 <2 (#{found})"]}
      end
    end

    test "a saturated slot", ctx do
      occupy(ctx.mac)
      {:ok, _} = Accounts.Daemons.set_max_concurrency(ctx.user.id, ctx.mac.id, 1)
      assert rejected(ctx.task, ctx.mac) == :location_saturated
    end

    test "a daemon that reports no evidence", ctx do
      online(ctx, ctx.mac, "macos", nil)

      assert {:placement_policy_unmet, ["service:docker (missing)", _]} =
               rejected(ctx.task, ctx.mac)
    end

    test "evidence from inside the project replaces the machine's own", ctx do
      {:ok, other} = Accounts.Projects.insert(ctx.user.id, %{name: "Other"})
      old = %{@rust | "version" => "1.79"}

      foreign = Map.put(old, "project_id", other.id)
      online(ctx, ctx.mac, "macos", [@docker, @rust, foreign])
      assert [{_, nil, []}] = decisions(ctx.task)

      own = Map.put(old, "project_id", ctx.project.id)
      online(ctx, ctx.mac, "macos", [@docker, own, @rust])

      assert {_, ["tool:rust >=1.85 <2 (found 1.79)"]} = rejected(ctx.task, ctx.mac)
    end
  end

  test "any alternative meets a requirement, and all failing ones are named", ctx do
    podman = [requirements: [[service("docker"), service("podman")]]]
    online(ctx, ctx.linux, "linux", [%{@docker | "name" => "podman"}])
    online(ctx, ctx.mac, "macos", [])

    assert [{_, nil, []}, {_, :placement_policy_unmet, [unmet]}] = decisions(task(ctx, podman))
    assert unmet == "service:docker (missing) or service:podman (missing)"

    platform = [requirements: [[%{kind: :os, name: "macos"}]]]

    assert [{_, :placement_policy_unmet, ["os:macos (found linux)"]}, {_, nil, []}] =
             decisions(task(ctx, platform))

    for {kind, name} <- [provider: "openai", harness: "codex"] do
      assert [{_, nil, []}, _] = decisions(task(ctx, requirements: [[%{kind: kind, name: name}]]))

      assert [{_, _, [unmet]}, _] =
               decisions(task(ctx, requirements: [[%{kind: kind, name: "absent"}]]))

      assert unmet == "#{kind}:absent (missing)"
    end
  end

  test "the machine with fewer occupied slots wins and equal load keeps ID order", ctx do
    task = task(ctx, repository_ids: [ctx.market.id])
    assert {:ok, %{id: first}} = Placement.select_connected_daemon(task)
    assert first == ctx.linux.id

    occupy(ctx.linux)
    assert {:ok, %{id: idle}} = Placement.select_connected_daemon(task)
    assert idle == ctx.mac.id

    # Load never outweighs eligibility.
    occupy(ctx.mac)
    occupy(ctx.mac)
    sibling = task(ctx, repository_ids: [ctx.gateway.id])
    assert {:ok, %{id: eligible}} = Placement.select_connected_daemon(sibling)
    assert eligible == ctx.mac.id
  end

  test "the larger of the policy's and the ticket's amounts is checked and reserved", ctx do
    defaults(ctx, resources: [%{name: "memory_mib", amount: 4}, %{name: "cpu_cores", amount: 1}])

    {:ok, task} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
        title: "Build",
        pinned_location_id: ctx.mac.location_id,
        placement_requirements: ["memory_mib:2"]
      })

    assert Placement.reservation(task) == %{"memory_mib" => 4, "cpu_cores" => 1}
    assert rejected(task, ctx.mac) == :resources_unknown

    ExecutionPool.update_daemon_budget(ctx.mac.id, %{"memory_mib" => 3, "cpu_cores" => 1})
    assert rejected(task, ctx.mac) == :insufficient_resources

    ExecutionPool.update_daemon_budget(ctx.mac.id, %{"memory_mib" => 4, "cpu_cores" => 1})
    assert {:ok, _} = Placement.execution_daemon(task, ctx.mac.id)
  end

  describe "dispatch" do
    setup ctx do
      SacrumWeb.Endpoint.subscribe("daemon:" <> ctx.mac.id)
      workflow = create_workflow(ctx.user, ctx.project)

      step = create_step(ctx.user, workflow, %{"harness" => "codex"})
      Repo.update!(Ecto.Changeset.change(workflow, initial_step_id: step.id))

      task = task(ctx, repository_ids: [ctx.gateway.id], requirements: [[service("docker")]])
      {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, Repo.reload!(workflow))
      {:ok, run} = Root.get_or_create(task)
      %{task: Repo.reload!(task), run: run, step: step}
    end

    test "a service lost after admission holds the run on its machine", ctx do
      assert ctx.run.actual_daemon_id == ctx.mac.id
      online(ctx, ctx.mac, "macos", [%{@docker | "status" => "unavailable"}])

      assert {:error, :stale_dispatch} = dispatch(ctx)
      assert executions_for_task(ctx.task.id) == []
      refute_received %Phoenix.Socket.Broadcast{event: "run_step"}

      assert {:error, {:placement_policy_unmet, ["service:docker (unavailable)"]}} =
               Scheduler.schedule_task_run(ctx.task.id, ctx.run.id)

      assert %{status: :queued, actual_daemon_id: owner} = recorded = Repo.reload!(ctx.run)
      assert owner == ctx.mac.id

      assert diagnosis(ctx) == %{
               "code" => "placement_policy_unmet",
               "category" => "MISSING_EVIDENCE",
               "automaticRetry" => true,
               "unmet" => ["service:docker (unavailable)"]
             }

      Scheduler.schedule_task_run(ctx.task.id, ctx.run.id)
      assert Repo.reload!(ctx.run) == recorded

      online(ctx, ctx.mac, "macos", [@docker])
      assert {:ok, _, _} = TaskRunPlacement.resolve_admission_options(ctx.task, ctx.run)
      assert Repo.reload!(ctx.run).admission_diagnosis == nil
      assert {:ok, _} = dispatch(ctx)
      assert_received %Phoenix.Socket.Broadcast{event: "run_step"}
    end

    test "an unacknowledged attempt is sent again only once the checkout returns", ctx do
      assert {:ok, execution} = dispatch(ctx)
      assert_received %Phoenix.Socket.Broadcast{event: "run_step"}

      inventory(ctx, ctx.mac, [ctx.market])
      assert {:error, :stale_dispatch} = dispatch(ctx)
      assert Repo.reload!(execution).status == "started"
      assert Repo.reload!(ctx.run).status == :executing
      refute_received %Phoenix.Socket.Broadcast{event: "run_step"}

      inventory(ctx, ctx.mac, [ctx.market, ctx.gateway])
      assert {:ok, %{id: id}} = dispatch(ctx)
      assert id == execution.id
      assert_received %Phoenix.Socket.Broadcast{event: "run_step"}
    end
  end

  test "runWorkflow names what the best machine lacks", ctx do
    workflow = create_workflow(ctx.user, ctx.project)
    step = create_step(ctx.user, workflow, %{"harness" => "codex"})
    Repo.update!(Ecto.Changeset.change(workflow, initial_step_id: step.id))

    task = task(ctx, requirements: [[service("postgres")]])
    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, Repo.reload!(workflow))

    assert [%{message: message}] =
             graphql(ctx, ~s|mutation { runWorkflow(taskId: "#{task.id}") { id } }|)[:errors]

    assert message == "No location meets the placement policy: service:postgres (missing)"
  end

  property "preview, selection and admission agree with an independent oracle", ctx do
    versions = member_of([nil, [1, 79], [1, 85], [1, 90], [2]])
    facts = tuple({versions, member_of(~w(ready unavailable unknown)), boolean()})

    check all(
            facts <- list_of(facts, length: 2),
            needs <- uniq_list_of(member_of([:gateway, :rust, :docker]), max_length: 3),
            max_runs: 60
          ) do
      fleet = Enum.zip([ctx.linux, ctx.mac], facts)
      for {daemon, facts} <- fleet, do: arrange(ctx, daemon, facts)
      task = task(ctx, additions(ctx, needs))

      expected = for {daemon, facts} <- fleet, do: {daemon.id, Enum.all?(needs, &met?(&1, facts))}
      actual = for {id, reason, _} <- decisions(task), do: {id, reason == nil}
      assert actual == expected

      for {id, eligible?} <- expected do
        assert match?({:ok, _}, Placement.execution_daemon(task, id)) == eligible?
      end

      case Enum.find(expected, &elem(&1, 1)) do
        nil ->
          assert {:error, {:placement_policy_unmet, _}} = Placement.select_connected_daemon(task)

        {id, true} ->
          assert {:ok, %{id: ^id}} = Placement.select_connected_daemon(task)
      end
    end
  end

  # Versions are integer lists here, which Erlang already orders by component.
  defp met?(:gateway, {_, _, present?}), do: present?
  defp met?(:docker, {_, status, _}), do: status == "ready"
  defp met?(:rust, {version, _, _}), do: version != nil and version >= [1, 85] and version < [2]

  defp arrange(ctx, daemon, {version, status, gateway?}) do
    inventory(ctx, daemon, if(gateway?, do: [ctx.market, ctx.gateway], else: [ctx.market]))
    rust = %{@rust | "version" => version && Enum.join(version, ".")}
    online(ctx, daemon, "linux", [%{@docker | "status" => status}, rust])
  end

  defp additions(ctx, needs) do
    requirements = %{rust: [tool("rust", "1.85", "2")], docker: [service("docker")]}

    [
      repository_ids: if(:gateway in needs, do: [ctx.gateway.id], else: []),
      requirements: for(need <- needs, need != :gateway, do: requirements[need])
    ]
  end

  # Checks that the preview and admission of one machine give the same answer.
  defp rejected(task, daemon) do
    assert [{id, reason, unmet}] = decisions(task)
    assert id == daemon.id
    assert {:error, rejection} = Placement.execution_daemon(task, daemon.id)
    assert {:error, ^rejection} = Placement.select_connected_daemon(task)

    case rejection do
      {^reason, ^unmet} -> rejection
      ^reason -> rejection
    end
  end

  defp decisions(task),
    do: Enum.map(Placement.explain(task), &{&1.daemon.id, &1.reason, &1.unmet})

  defp service(name), do: %{kind: :service, name: name}

  defp tool(name, minimum, below),
    do: %{kind: :tool, name: name, minimum_version: minimum, below_version: below}

  defp policy(attrs) do
    {requirements, attrs} = Keyword.pop(attrs, :requirements, [])

    {:ok, policy} =
      attrs
      |> Map.new()
      |> Map.merge(%{version: 1, requirements: Enum.map(requirements, &%{any_of: &1})})
      |> PlacementPolicy.new()

    policy
  end

  defp defaults(ctx, attrs) do
    {:ok, _} =
      Repo.ProjectRepositories.put_policy(ctx.user.id, ctx.project.id, policy(attrs))
  end

  defp task(ctx, additions \\ [], pin \\ nil) do
    {:ok, task} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
        title: "Build",
        pinned_location_id: pin
      })

    {:ok, task} =
      Repo.ProjectRepositories.put_additions(ctx.user.id, task.id, policy(additions))

    task
  end

  defp declare(ctx, name) do
    {:ok, repository} =
      Repo.ProjectRepositories.create(ctx.user.id, ctx.project.id, %{
        name: name,
        origin: "example.com/team/#{name}"
      })

    repository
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

    %{
      id: daemon.id,
      location_id: daemon.location_id,
      credential_id: credential.id,
      record: daemon
    }
  end

  # A complete snapshot, so repositories it leaves out are absent.
  defp inventory(ctx, daemon, repositories) do
    {:ok, cursor} = Accounts.CheckoutInventories.open(daemon.record)

    {:ok, _} =
      Accounts.CheckoutInventories.report(daemon.record, %{
        "version" => 2,
        "generation" => cursor.generation,
        "sequence" => cursor.sequence + 1,
        "complete" => true,
        "ttl_seconds" => 300,
        "checkouts" => [%{"project_id" => ctx.project.id}],
        "repositories" =>
          for repository <- repositories do
            %{
              "repository_id" => repository.id,
              "origin" => repository.origin,
              "ready" => true,
              "revision" => String.duplicate("a", 40)
            }
          end
      })
  end

  defp expire_absence do
    Repo.update_all(Sacrum.Repo.Schemas.CheckoutInventory,
      set: [repositories_expire_at: DateTime.add(DateTime.utc_now(), -1)]
    )
  end

  defp online(ctx, daemon, os, entries, opts \\ []) do
    capabilities = %{"providers" => %{"openai" => true}, "harnesses" => %{"codex" => true}}
    evidence = %{"version" => 1, "ttl_seconds" => opts[:ttl] || 90, "entries" => entries}
    report = %{"os" => os, "capabilities" => capabilities}

    {:ok, report} =
      DaemonReport.parse(if entries, do: Map.put(report, "evidence", evidence), else: report)

    received = DateTime.add(DateTime.utc_now(), -(opts[:age] || 0))
    DaemonConnectionRegistry.unregister(daemon.id)

    :ok =
      DaemonConnectionRegistry.register(daemon.id, %{
        user_id: ctx.user.id,
        credential_id: daemon.credential_id,
        metrics: DaemonReport.merge_metrics(report, nil, false, received)
      })
  end

  defp occupy(daemon) do
    {:ok, slot} =
      ExecutionPool.request_slot(self(), 1000,
        daemon_id: daemon.id,
        attempt_id: Ecto.UUID.generate()
      )

    on_exit(fn -> ExecutionPool.release_slot(slot) end)
  end

  defp dispatch(ctx) do
    ExecutionDispatcher.create_and_dispatch(
      Repo.Tasks.preload_for_rendering(Repo.reload!(ctx.task)),
      Repo.preload(ctx.step, :workflow),
      Repo.reload!(ctx.run)
    )
  end

  defp diagnosis(ctx) do
    query = """
    { activeRun(taskId: "#{ctx.task.id}") {
      admissionDiagnosis { code category automaticRetry unmet }
    } }
    """

    graphql(ctx, query)[:data]["activeRun"]["admissionDiagnosis"]
  end

  defp graphql(ctx, query) do
    {:ok, result} =
      Absinthe.run(query, SacrumWeb.Graphql.Schema, context: %{current_user: ctx.user})

    result
  end
end
