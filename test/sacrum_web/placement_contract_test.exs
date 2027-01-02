defmodule SacrumWeb.PlacementContractTest do
  @moduledoc """
  Replays the language-neutral fixtures shared with the Vertebrae clients over
  GraphQL and the daemon channel. See `docs/placement-contract.md`.
  """
  use SacrumWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.ChannelTest
  alias Phoenix.ChannelTest
  alias Sacrum.{Accounts, DaemonConnectionRegistry, Repo, RevisionEvidence}
  alias Sacrum.Orchestrator.TaskRuns.Root

  alias Sacrum.Repo.Schemas.{
    CheckoutInventory,
    Project,
    ProjectRepository,
    RepositoryCheckout,
    Task
  }

  alias Sacrum.Tasks.Placement
  alias SacrumWeb.UserSocket

  @fixtures Path.expand("../support/fixtures", __DIR__)
  @market "0f4dbf4e-6a5e-4a53-9d0c-0a4f1c7f9a01"
  @gateway "0f4dbf4e-6a5e-4a53-9d0c-0a4f1c7f9a02"
  @foreign_repository "0f4dbf4e-6a5e-4a53-9d0c-0a4f1c7f9aff"
  @project "0f4dbf4e-6a5e-4a53-9d0c-0a4f1c7f9b01"
  @policy """
  version repositoryIds resources { name amount }
  requirements { anyOf { kind name minimumVersion belowVersion } }
  """
  @set_policy """
  mutation($id: Uuid4!, $policy: PlacementPolicyInput) {
    setProjectPlacementPolicy(projectId: $id, policy: $policy) { placementPolicy { #{@policy} } }
  }
  """
  @set_additions """
  mutation($id: Uuid4!, $policy: PlacementPolicyInput) {
    setTaskPlacementAdditions(taskId: $id, additions: $policy) {
      placementAdditions { #{@policy} } effectivePlacementPolicy { #{@policy} }
    }
  }
  """

  setup do
    user = create_user()
    other = create_user(%{email: "other@example.com", username: "other"})
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Fleet"})

    # The fixtures name this one in project-specific evidence.
    Repo.insert!(%Project{id: @project, user_id: user.id, name: "Override", slug: "override"})
    {:ok, foreign} = Accounts.Projects.insert(other.id, %{name: "Foreign"})

    declare(user, project, @market, "market_processor")
    declare(user, project, @gateway, "trade_gateway")
    declare(other, foreign, @foreign_repository, "market_processor")

    {daemon, token} = enroll(user)

    %{
      user: user,
      other: other,
      conn: authenticate(build_conn(), user),
      other_conn: authenticate(build_conn(), other),
      project: project,
      foreign: foreign,
      daemon: daemon,
      channel: join_daemon(daemon, token)
    }
  end

  for fixture <-
        @fixtures |> Path.join("placement_policies.json") |> File.read!() |> Jason.decode!() do
    test "policy: #{fixture["name"]}", ctx do
      fixture = unquote(Macro.escape(fixture))
      variables = %{id: ctx.project.id, policy: fixture["input"]}
      result = graphql(ctx.conn, @set_policy, variables)

      if fixture["stored"] do
        assert result["data"]["setProjectPlacementPolicy"]["placementPolicy"] == fixture["stored"]
        assert read_policy(ctx) == fixture["stored"]
      else
        assert [%{"message" => message} | _] = result["errors"]
        if fixture["error"], do: assert(message =~ ~r/\A#{Regex.escape(fixture["error"])}:/)
        refute inspect(result) =~ ~r/ghp_|akia/i
        assert read_policy(ctx) == nil
      end
    end
  end

  for fixture <-
        @fixtures |> Path.join("capability_evidence.json") |> File.read!() |> Jason.decode!() do
    test "evidence: #{fixture["name"]}", ctx do
      fixture = unquote(Macro.escape(fixture))
      ref = ChannelTest.push(ctx.channel, "report", fixture["report"])

      if fixture["reason"] do
        reason = fixture["reason"]
        assert_reply ref, :error, %{reason: ^reason}
        assert read_evidence(ctx) == nil
        assert DaemonConnectionRegistry.metrics(ctx.daemon.id) == nil
      else
        assert_reply ref, :ok, reply
        assert Map.has_key?(reply, :evidence_version) == (fixture["entries"] != nil)
        age_evidence(ctx, fixture["age_seconds"])
        assert read_evidence(ctx) == fixture["entries"]
      end
    end
  end

  for fixture <-
        @fixtures |> Path.join("inference_evidence.json") |> File.read!() |> Jason.decode!() do
    test "inference: #{fixture["name"]}", ctx do
      fixture = unquote(Macro.escape(fixture))
      ref = ChannelTest.push(ctx.channel, "report", fixture["report"])

      if fixture["reason"] do
        reason = fixture["reason"]
        assert_reply ref, :error, %{reason: ^reason}
        assert read_inference(ctx) == nil
      else
        assert_reply ref, :ok, reply
        assert Map.has_key?(reply, :inference_version) == (fixture["entries"] != nil)
        age_evidence(ctx, fixture["age_seconds"], :inference)
        assert read_inference(ctx) == fixture["entries"]
      end
    end
  end

  for fixture <-
        @fixtures |> Path.join("revision_evidence.json") |> File.read!() |> Jason.decode!() do
    test "revisions: #{fixture["name"]}", ctx do
      fixture = unquote(Macro.escape(fixture))
      ref = ChannelTest.push(ctx.channel, "report", fixture["report"])

      if fixture["reason"] do
        reason = fixture["reason"]
        assert_reply ref, :error, %{reason: ^reason}
        assert DaemonConnectionRegistry.metrics(ctx.daemon.id) == nil
      else
        assert_reply ref, :ok, reply
        assert Map.has_key?(reply, :revisions_version) == is_map(fixture["report"]["revisions"])
        age_evidence(ctx, fixture["age_seconds"], :revisions)
        evidence = DaemonConnectionRegistry.metrics(ctx.daemon.id)[:revisions]

        for {revision, problem} <- fixture["problems"] do
          assert RevisionEvidence.problem(evidence, @project, revision, DateTime.utc_now()) ==
                   problem
        end
      end
    end
  end

  for fixture <-
        @fixtures |> Path.join("repository_inventories.json") |> File.read!() |> Jason.decode!() do
    test "inventory: #{fixture["name"]}", ctx do
      fixture = unquote(Macro.escape(fixture))
      generation = open(ctx.channel)

      for step <- fixture["steps"] do
        snapshot = Map.put(step["snapshot"], "generation", generation)
        ref = ChannelTest.push(ctx.channel, "checkout_inventory", snapshot)

        if step["reason"] do
          reason = step["reason"]
          assert_reply ref, :error, %{reason: ^reason} = reply
          refute inspect(reply) =~ "hunter2"
        else
          assert_reply ref, :ok, reply
          assert reply[:repository_ids] == step["accepted"]
        end
      end

      age_inventory(fixture["age_seconds"])
      assert read_repositories(ctx) == fixture["repositories"]
    end
  end

  test "evidence survives a plain heartbeat and never affects health", ctx do
    report = %{
      "version" => 1,
      "capabilities" => %{"tools" => %{"git" => true}},
      "evidence" => %{
        "version" => 1,
        "ttl_seconds" => 90,
        "entries" => [%{"kind" => "service", "name" => "docker", "status" => "unavailable"}]
      }
    }

    assert_reply ChannelTest.push(ctx.channel, "report", report), :ok, %{evidence_version: 1}
    evidence = read_evidence(ctx)
    assert [%{"status" => "UNAVAILABLE"}] = evidence

    assert_reply ChannelTest.push(ctx.channel, "heartbeat", %{}), :ok, reply
    assert reply == %{accepted: true, report_version: 1}
    assert read_evidence(ctx) == evidence
    assert {:ok, %{health: "healthy"}} = Accounts.Daemons.get_snapshot(ctx.user.id, ctx.daemon.id)

    cleared = put_in(report, ["evidence", "entries"], [])
    assert_reply ChannelTest.push(ctx.channel, "report", cleared), :ok
    assert read_evidence(ctx) == []
  end

  test "ticket additions extend the project defaults and null clears them", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Build"})

    defaults =
      policy([@market], [[tool("git")]], [{"cpu_cores", 4}, {"memory_mib", 1024}])

    additions =
      policy([@market, @gateway], [[tool("forge")]], [{"cpu_cores", 2}, {"disk_mib", 9}])

    assert %{"data" => %{"setTaskPlacementAdditions" => only}} =
             graphql(ctx.conn, @set_additions, %{id: task.id, policy: additions})

    assert only == %{"placementAdditions" => additions, "effectivePlacementPolicy" => additions}

    graphql(ctx.conn, @set_policy, %{id: ctx.project.id, policy: defaults})
    query = "query($id: Uuid4!) { task(id: $id) { effectivePlacementPolicy { #{@policy} } } }"
    read = fn -> graphql(ctx.conn, query, %{id: task.id})["data"]["task"] end

    assert read.()["effectivePlacementPolicy"] ==
             policy([@market, @gateway], [[tool("git")], [tool("forge")]], [
               {"cpu_cores", 4},
               {"disk_mib", 9},
               {"memory_mib", 1024}
             ])

    graphql(ctx.conn, @set_additions, %{id: task.id, policy: nil})
    assert read.()["effectivePlacementPolicy"] == defaults
    graphql(ctx.conn, @set_policy, %{id: ctx.project.id, policy: nil})
    assert read.()["effectivePlacementPolicy"] == nil

    assert [%{"message" => "policy is required" <> _}] =
             graphql(ctx.conn, @set_policy, %{id: ctx.project.id})["errors"]
  end

  test "additions cannot change under an active run", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Build"})
    {:ok, _run} = Root.get_or_create(task)

    assert %{"errors" => [%{"message" => "workspace_locked"}]} =
             graphql(ctx.conn, @set_additions, %{id: task.id, policy: %{version: 1}})

    assert Repo.reload!(task).placement_additions == nil
  end

  test "another account can neither read nor change policy and repositories", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Build"})
    before = {Repo.reload!(ctx.project), Repo.reload!(task), Repo.all(ProjectRepository)}

    for {query, id} <- [
          {@set_policy, ctx.project.id},
          {@set_additions, task.id},
          {"mutation($id: Uuid4!) { deleteProjectRepository(id: $id) { id } }", @market},
          {~s|mutation($id: Uuid4!) { updateProjectRepository(id: $id, name: "x") { id } }|,
           @market},
          {~s|mutation($id: Uuid4!) { createProjectRepository(projectId: $id, name: "x", origin: "example.com/x") { id } }|,
           ctx.project.id}
        ] do
      assert %{"errors" => [%{"message" => "not_found"}]} =
               graphql(ctx.other_conn, query, %{id: id, policy: %{version: 1}})
    end

    assert {Repo.reload!(ctx.project), Repo.reload!(task), Repo.all(ProjectRepository)} == before

    {:ok, second} = Accounts.Projects.insert(ctx.user.id, %{name: "Second"})

    assert %{"errors" => [%{"message" => "unknown repositories" <> _}]} =
             graphql(ctx.conn, @set_policy, %{
               id: second.id,
               policy: %{version: 1, repositoryIds: [@market]}
             })

    assert Accounts.ProjectRepositories.by_project(ctx.other.id, [ctx.project.id]) == %{}
    assert Accounts.ProjectRepositories.observations(ctx.other.id, [@market]) == %{}
  end

  test "repositories keep their ID, and a new origin discards earlier observations", ctx do
    generation = open(ctx.channel)

    snapshot = %{
      "version" => 2,
      "generation" => generation,
      "sequence" => 1,
      "complete" => false,
      "ttl_seconds" => 300,
      "checkouts" => [],
      "repositories" => [entry(@market, "example.com/team/market_processor")]
    }

    assert_reply ChannelTest.push(ctx.channel, "checkout_inventory", snapshot), :ok
    update = &graphql(ctx.conn, &1, %{id: @market})

    renamed =
      update.(
        ~s|mutation($id: Uuid4!) { updateProjectRepository(id: $id, name: "processor") { id name } }|
      )

    assert renamed["data"]["updateProjectRepository"] == %{"id" => @market, "name" => "processor"}
    assert read_repositories(ctx)[@market]["readiness"] == "READY"

    moved =
      update.(
        ~s|mutation($id: Uuid4!) { updateProjectRepository(id: $id, origin: "git@Example.com:new/processor.git") { id origin } }|
      )

    assert moved["data"]["updateProjectRepository"] ==
             %{"id" => @market, "origin" => "example.com/new/processor"}

    assert read_repositories(ctx)[@market]["discovery"] == "UNKNOWN"

    assert_reply ChannelTest.push(ctx.channel, "checkout_inventory", %{snapshot | "sequence" => 2}),
                 :error,
                 %{reason: "unknown_repository", repository_ids: [@market]}
  end

  test "declarations reject paths, credentials, duplicates and too many entries", ctx do
    create = fn name, origin ->
      Accounts.ProjectRepositories.create(ctx.user.id, ctx.project.id, %{
        name: name,
        origin: origin
      })
    end

    for {name, origin} <- [
          {"/srv/app", "example.com/team/app"},
          {"../app", "example.com/team/app"},
          {"ghp_" <> String.duplicate("a", 36), "example.com/team/app"},
          {"app", "/srv/app"},
          {"app", "https://user:hunter2@example.com/team/app"},
          {"app", nil},
          {"market_processor", "example.com/team/app"},
          {"app", "ssh://git@example.com/team/market_processor.git"}
        ] do
      assert {:error, %Ecto.Changeset{} = changeset} = create.(name, origin)
      refute inspect(changeset.errors) =~ "hunter2"
    end

    for n <- 3..100, do: assert({:ok, _} = create.("r#{n}", "example.com/team/r#{n}"))

    assert {:error, "a project can declare at most 100" <> _} =
             create.("r101", "example.com/r101")
  end

  test "a required repository cannot be deleted", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Build"})
    delete = fn id -> Accounts.ProjectRepositories.delete(ctx.user.id, id) end
    graphql(ctx.conn, @set_policy, %{id: ctx.project.id, policy: policy([@market], [], [])})
    graphql(ctx.conn, @set_additions, %{id: task.id, policy: policy([@gateway], [], [])})

    assert {:error, "repository is required" <> _} = delete.(@market)
    assert {:error, "repository is required" <> _} = delete.(@gateway)

    graphql(ctx.conn, @set_policy, %{id: ctx.project.id, policy: nil})
    Repo.delete!(task)
    assert {:ok, _} = delete.(@market)
    assert {:ok, _} = delete.(@gateway)
  end

  test "a policy changes no decision while the project does not require capabilities", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Build"})
    unmet = policy([@gateway], [[tool("missing")]], [{"cpu_cores", 999}])

    for locations <- [false, true] do
      project = Repo.get!(Project, ctx.project.id)
      {:ok, _} = Accounts.Projects.update(project, %{require_locations: locations})

      graphql(ctx.conn, @set_policy, %{id: project.id, policy: nil})
      before = decisions(ctx, task)
      assert match?({{:ok, _}, _}, before) == not locations

      graphql(ctx.conn, @set_policy, %{id: project.id, policy: unmet})
      assert decisions(ctx, task) == before
      assert Placement.reservation(Repo.get!(Task, task.id)) == %{}
    end
  end

  test "repositories and their locations are each read once for any number of projects", ctx do
    for n <- 1..3 do
      {:ok, project} = Accounts.Projects.insert(ctx.user.id, %{name: "Extra #{n}"})
      declare(ctx.user, project, Ecto.UUID.generate(), "app")
    end

    {_, statements} =
      Sacrum.QueryCounter.capture_with_tasks(fn ->
        assert {:ok, %{data: %{"projects" => [_, _, _, _, _]}}} =
                 Absinthe.run(
                   "{ projects { repositories { locations { discovery } } } }",
                   SacrumWeb.Graphql.Schema,
                   context: %{current_user: ctx.user}
                 )
      end)

    assert Enum.count(statements, &(&1 =~ ~s(FROM "project_repositories"))) == 2
  end

  defp decisions(ctx, task) do
    task = Repo.get!(Task, task.id)

    {Placement.execution_daemon(task, ctx.daemon.id),
     Enum.map(Placement.explain(task), &{&1.daemon.id, &1.reason, &1.unmet})}
  end

  defp policy(ids, requirements, resources) do
    %{
      "version" => 1,
      "repositoryIds" => ids,
      "requirements" => Enum.map(requirements, &%{"anyOf" => &1}),
      "resources" => for({name, n} <- resources, do: %{"name" => name, "amount" => n})
    }
  end

  defp tool(name),
    do: %{"kind" => "TOOL", "name" => name, "minimumVersion" => nil, "belowVersion" => nil}

  defp entry(id, origin) do
    %{
      "repository_id" => id,
      "origin" => origin,
      "ready" => true,
      "revision" => String.duplicate("a", 40)
    }
  end

  defp read_policy(ctx) do
    query = "query($id: Uuid4!) { project(id: $id) { placementPolicy { #{@policy} } } }"
    graphql(ctx.conn, query, %{id: ctx.project.id})["data"]["project"]["placementPolicy"]
  end

  defp read_evidence(ctx) do
    query = """
    query($id: Uuid4!) { daemon(id: $id) {
      capabilityEvidence { expiresAt entries { kind name status version projectId } }
    } }
    """

    graphql(ctx.conn, query, %{id: ctx.daemon.id})["data"]["daemon"]["capabilityEvidence"][
      "entries"
    ]
  end

  defp read_inference(ctx) do
    query = """
    query($id: Uuid4!) { daemon(id: $id) {
      inferenceEvidence { entries { provider harness status operations models } }
    } }
    """

    graphql(ctx.conn, query, %{id: ctx.daemon.id})["data"]["daemon"]["inferenceEvidence"][
      "entries"
    ]
  end

  defp read_repositories(ctx) do
    query = """
    query($id: Uuid4!) { project(id: $id) {
      repositories { id locations { locationId discovery readiness revision } }
    } }
    """

    location = ctx.daemon.location_id

    for repository <-
          graphql(ctx.conn, query, %{id: ctx.project.id})["data"]["project"]["repositories"],
        into: %{} do
      assert [%{"locationId" => ^location} = row] = repository["locations"]
      {repository["id"], Map.delete(row, "locationId")}
    end
  end

  defp age_evidence(ctx, seconds, field \\ :evidence)
  defp age_evidence(_, 0, _), do: :ok

  defp age_evidence(ctx, seconds, field) do
    metrics = DaemonConnectionRegistry.metrics(ctx.daemon.id)
    aged = update_in(metrics[field].expires_at, &DateTime.add(&1, -seconds))

    :sys.replace_state(ctx.channel.channel_pid, fn state ->
      DaemonConnectionRegistry.update_metrics(ctx.daemon.id, aged)
      state
    end)
  end

  defp age_inventory(seconds) do
    for {schema, field} <- [
          {RepositoryCheckout, :expires_at},
          {CheckoutInventory, :repositories_expire_at}
        ] do
      Repo.update_all(
        from(r in schema,
          update: [set: [{^field, datetime_add(field(r, ^field), ^(-seconds), "second")}]]
        ),
        []
      )
    end
  end

  defp declare(user, project, id, name) do
    Repo.insert!(%ProjectRepository{
      id: id,
      user_id: user.id,
      project_id: project.id,
      name: name,
      origin: "example.com/team/#{name}"
    })
  end

  defp enroll(user) do
    {:ok, daemon, bootstrap} = Accounts.Daemons.create(user.id)

    {:ok, daemon, pair} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap, location_id: Ecto.UUID.generate())

    {daemon, pair.access_token}
  end

  defp join_daemon(daemon, token) do
    {:ok, socket} =
      ChannelTest.connect(UserSocket, %{"daemon_id" => daemon.id, "access_token" => token})

    {:ok, _, channel} = subscribe_and_join(socket, "daemon:#{daemon.id}")
    channel
  end

  defp open(channel) do
    assert_reply ChannelTest.push(channel, "inventory_open", %{}), :ok, %{
      version: 1,
      versions: [1, 2],
      generation: generation
    }

    generation
  end

  defp graphql(conn, query, variables),
    do: conn |> post("/graphql", %{query: query, variables: variables}) |> json_response(200)
end
