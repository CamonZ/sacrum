defmodule SacrumWeb.CheckoutInventoryChannelTest do
  use SacrumWeb.ConnCase, async: false
  import Phoenix.ChannelTest
  alias Phoenix.ChannelTest
  alias Sacrum.Accounts
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.ProjectLocation
  alias Sacrum.Tasks.Placement
  alias SacrumWeb.UserSocket

  @origin "https://example.com/team/shared.git"

  setup do
    user = create_user()
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Shared", origin: @origin})
    {daemon, token} = enroll(user, location_id: Ecto.UUID.generate())

    %{
      user: user,
      conn: authenticate(build_conn(), user),
      project: project,
      daemon: daemon,
      token: token,
      channel: join_daemon(daemon, token)
    }
  end

  test "removal, delayed reports and reconnect never restore authority", ctx do
    {:ok, project} = Accounts.Projects.update(ctx.project, %{require_locations: true})
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, project.id, %{title: "Placed"})
    first = open(ctx.channel)

    assert accept(ctx.channel, inventory(first, 1, true, [origin()])) == [project.id]
    assert availability(ctx) == facts("PRESENT", "UNDECIDED", "UNKNOWN", false)
    assert {:error, _} = Placement.execution_daemon(task, ctx.daemon.id)

    membership = set_policy(ctx, true)
    report = ready_report(project, membership, 1)
    assert_reply ChannelTest.push(ctx.channel, "checkout_report", report), :ok
    assert availability(ctx) == facts("PRESENT", "ALLOWED", "READY", true)
    assert {:ok, _} = Placement.execution_daemon(task, ctx.daemon.id)

    age_report(-301)
    assert availability(ctx) == facts("PRESENT", "ALLOWED", "STALE", false)
    age_report(0)

    assert accept(ctx.channel, inventory(first, 2, false, [])) == [project.id]
    assert accept(ctx.channel, inventory(first, 3, true, [])) == []

    # A delayed readiness report cannot stand in for a removed checkout.
    assert_reply ChannelTest.push(
                   ctx.channel,
                   "checkout_report",
                   ready_report(project, membership, 2)
                 ),
                 :ok

    assert availability(ctx) == facts("ABSENT", "ALLOWED", "READY", false)
    assert {:error, _} = Placement.execution_daemon(task, ctx.daemon.id)

    disconnect(ctx.channel)
    channel = join_daemon(ctx.daemon, ctx.token)
    second = open(channel)
    delayed = inventory(first, 4, true, [origin()])
    assert reject(channel, delayed) == %{reason: "stale_report"}
    assert availability(ctx) == facts("ABSENT", "ALLOWED", "READY", false)

    set_policy(ctx, false)
    snapshot = inventory(second, 1, true, [origin()])
    assert accept(channel, snapshot) == [project.id]
    assert accept(channel, snapshot) == [project.id]
    assert reject(channel, inventory(second, 1, true, [])) == %{reason: "stale_report"}
    assert availability(ctx) == facts("PRESENT", "DENIED", "UNKNOWN", false)
    assert {:error, _} = Placement.execution_daemon(task, ctx.daemon.id)

    disconnect(channel)
    assert availability(ctx) == facts("PRESENT", "DENIED", "UNKNOWN", false)
  end

  test "rejected snapshots change nothing and the same sequence stays usable", ctx do
    other = create_user(%{email: "other@example.com", username: "other"})
    {:ok, foreign} = Accounts.Projects.insert(other.id, %{name: "Foreign", origin: @origin})
    {:ok, local} = Accounts.Projects.insert(ctx.user.id, %{name: "Not Git"})
    missing = Ecto.UUID.generate()
    generation = open(ctx.channel)
    valid = inventory(generation, 1, true, [origin(), %{"project_id" => local.id}])

    for id <- [foreign.id, missing] do
      checkouts = [%{"project_id" => local.id}, %{"project_id" => id}]

      assert reject(ctx.channel, inventory(generation, 1, true, checkouts)) ==
               %{reason: "unknown_project", project_ids: [id]}
    end

    for origin <- ["https://user:hunter2@example.com/team/shared", "/srv/shared", nil] do
      payload = inventory(generation, 1, true, [%{"origin" => origin}])
      assert reject(ctx.channel, payload) == %{reason: "invalid_origin"}
    end

    for payload <- [
          %{},
          Map.put(valid, "location_id", ctx.daemon.location_id),
          %{valid | "version" => 2},
          %{valid | "sequence" => 0},
          %{valid | "complete" => nil},
          %{valid | "generation" => "bad"},
          %{valid | "checkouts" => [%{"project_id" => local.id, "origin" => @origin}]},
          %{valid | "checkouts" => [%{"project_id" => "bad"}]},
          %{valid | "checkouts" => List.duplicate(origin(), 501)}
        ] do
      assert reject(ctx.channel, payload) == %{reason: "invalid_report"}
    end

    assert graphql(ctx.conn, "{ projects { availability { locationId } } }") ==
             %{"projects" => [%{"availability" => []}, %{"availability" => []}]}

    assert accept(ctx.channel, valid) == Enum.sort([ctx.project.id, local.id])
  end

  test "a daemon without a location cannot open an inventory", ctx do
    {daemon, token} = enroll(ctx.user, [])
    channel = join_daemon(daemon, token)

    assert_reply ChannelTest.push(channel, "inventory_open", %{}), :error, %{
      reason: "location_unbound"
    }

    assert reject(channel, inventory(Ecto.UUID.generate(), 1, true, [])) ==
             %{reason: "location_unbound"}
  end

  test "deleting a project or daemon removes its discovery", ctx do
    generation = open(ctx.channel)
    accept(ctx.channel, inventory(generation, 1, true, [origin()]))
    {:ok, _} = Accounts.Projects.delete(ctx.project)
    assert accept(ctx.channel, inventory(generation, 2, false, [])) == []

    {:ok, project} = Accounts.Projects.insert(ctx.user.id, %{name: "Again", origin: @origin})
    assert accept(ctx.channel, inventory(generation, 3, true, [origin()])) == [project.id]
    Repo.delete!(ctx.daemon)
    assert availability(%{ctx | project: project}) == nil
  end

  test "owners set a canonical origin and credentials are never echoed", ctx do
    update = fn origin ->
      ctx.conn
      |> post("/graphql", %{
        query: """
        mutation($id: Uuid4!, $origin: String) {
          updateProject(id: $id, origin: $origin) { origin }
        }
        """,
        variables: %{id: ctx.project.id, origin: origin}
      })
      |> json_response(200)
    end

    assert update.("git@Example.com:team/moved.git")["data"] ==
             %{"updateProject" => %{"origin" => "example.com/team/moved"}}

    rejected = update.("https://user:hunter2@example.com/team/moved")
    assert [%{"message" => _}] = rejected["errors"]
    refute inspect(rejected) =~ "hunter2"

    assert update.(nil)["data"] == %{"updateProject" => %{"origin" => nil}}
  end

  test "request logs filter origins at any depth" do
    params = %{"checkouts" => [%{"origin" => "https://user:hunter2@example.com/a"}]}
    refute inspect(Phoenix.Logger.filter_values(params)) =~ "hunter2"
  end

  test "listing availability uses one query for any number of projects", ctx do
    query = "{ projects { id availability { locationId } } }"
    for n <- 1..4, do: {:ok, _} = Accounts.Projects.insert(ctx.user.id, %{name: "Extra #{n}"})

    parent = self()

    # Absinthe runs the batch in a task that lists this process as its caller.
    :telemetry.attach(
      {__MODULE__, parent},
      [:sacrum, :repo, :query],
      fn _, _, %{query: statement}, _ ->
        if parent in Process.get(:"$callers", []) and statement =~ "project_checkouts",
          do: send(parent, :availability_query)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, parent}) end)

    assert %{"projects" => [_, _, _, _, _]} = graphql(ctx.conn, query)
    assert_received :availability_query
    refute_received :availability_query
  end

  defp facts(discovery, policy, readiness, available) do
    %{
      "discovery" => discovery,
      "policy" => policy,
      "readiness" => readiness,
      "available" => available
    }
  end

  defp availability(ctx) do
    query =
      ~s|{ project(id: "#{ctx.project.id}") { availability { discovery policy readiness available } } }|

    ctx.conn |> graphql(query) |> get_in(["project", "availability"]) |> List.first()
  end

  defp age_report(seconds) do
    Repo.update_all(ProjectLocation,
      set: [reported_at: DateTime.add(DateTime.utc_now(), seconds)]
    )
  end

  defp set_policy(ctx, enabled) do
    {:ok, membership} =
      Accounts.ProjectLocations.set(
        ctx.user.id,
        ctx.project.id,
        ctx.daemon.location_id,
        enabled
      )

    membership
  end

  defp ready_report(project, membership, sequence) do
    %{
      "project_id" => project.id,
      "generation" => membership.generation,
      "sequence" => sequence,
      "ready" => true,
      "revision" => String.duplicate("a", 40)
    }
  end

  defp inventory(generation, sequence, complete, checkouts) do
    %{
      "version" => 1,
      "generation" => generation,
      "sequence" => sequence,
      "complete" => complete,
      "checkouts" => checkouts
    }
  end

  defp origin, do: %{"origin" => "git@example.com:team/shared.git"}

  defp open(channel) do
    assert_reply ChannelTest.push(channel, "inventory_open", %{}), :ok, %{
      version: 1,
      generation: generation,
      sequence: 0
    }

    generation
  end

  defp accept(channel, %{"sequence" => sequence} = payload) do
    assert_reply ChannelTest.push(channel, "checkout_inventory", payload), :ok, %{
      sequence: ^sequence,
      project_ids: ids
    }

    ids
  end

  defp reject(channel, payload) do
    assert_reply ChannelTest.push(channel, "checkout_inventory", payload), :error, reason
    reason
  end

  defp enroll(user, opts) do
    {:ok, daemon, bootstrap} = Accounts.Daemons.create(user.id)
    {:ok, daemon, pair} = Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap, opts)
    {daemon, pair.access_token}
  end

  defp join_daemon(daemon, token) do
    {:ok, socket} =
      ChannelTest.connect(UserSocket, %{"daemon_id" => daemon.id, "access_token" => token})

    {:ok, _, channel} = subscribe_and_join(socket, "daemon:#{daemon.id}")
    channel
  end

  defp disconnect(channel) do
    Process.unlink(channel.channel_pid)
    ref = Process.monitor(channel.channel_pid)
    close(channel)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  defp graphql(conn, query),
    do: conn |> post("/graphql", %{query: query}) |> json_response(200) |> Map.fetch!("data")
end
