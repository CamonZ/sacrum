defmodule SacrumWeb.ProjectLocationsTest do
  use SacrumWeb.ConnCase, async: false
  import Phoenix.ChannelTest
  alias Phoenix.ChannelTest
  alias Sacrum.Accounts
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.ProjectLocation
  alias Sacrum.Tasks.Placement
  alias SacrumWeb.UserSocket

  setup do
    user = create_user()
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Shared"})
    %{user: user, conn: authenticate(build_conn(), user), project: project}
  end

  defp enroll(user, opts) do
    {:ok, daemon, bootstrap} = Accounts.Daemons.create(user.id)
    {:ok, daemon, pair} = Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap, opts)

    {:ok, socket} =
      ChannelTest.connect(UserSocket, %{
        "daemon_id" => daemon.id,
        "access_token" => pair.access_token
      })

    {:ok, _, channel} = subscribe_and_join(socket, "daemon:#{daemon.id}")
    {daemon, channel}
  end

  defp graphql(conn, query), do: conn |> post("/graphql", %{query: query}) |> json_response(200)

  defp set(conn, project, daemon, enabled) do
    graphql(conn, """
    mutation { setProjectLocation(projectId: "#{project.id}", locationId: "#{daemon.location_id}", enabled: #{enabled}) {
      enabled generation ready sequence revision reportedAt
    } }
    """)
  end

  defp adopt(conn, project, enabled) do
    result =
      graphql(conn, """
      mutation { updateProject(id: "#{project.id}", requireLocations: #{enabled}) { requireLocations } }
      """)

    assert result["data"]["updateProject"]["requireLocations"] == enabled
  end

  defp report(project, generation) do
    %{
      "project_id" => project.id,
      "generation" => generation,
      "ready" => true,
      "sequence" => 1,
      "revision" => String.duplicate("a", 40)
    }
  end

  test "owner controls many-to-many desired state and only the bound daemon can report", ctx do
    {a, first} = enroll(ctx.user, location_id: Ecto.UUID.generate())
    {b, second} = enroll(ctx.user, location_id: Ecto.UUID.generate())

    for daemon <- [a, b] do
      {:ok, private} = Accounts.Projects.insert(ctx.user.id, %{name: "Private #{daemon.id}"})

      for project <- [ctx.project, private] do
        assert %{"data" => %{"setProjectLocation" => %{"enabled" => true}}} =
                 set(ctx.conn, project, daemon, true)
      end
    end

    assert_reply ChannelTest.push(first, "project_locations", %{}), :ok, %{locations: locations}
    assert length(locations) == 2
    shared = Enum.find(locations, &(&1.project_id == ctx.project.id))
    payload = report(ctx.project, shared.generation)
    assert_reply ChannelTest.push(second, "checkout_report", payload), :error

    assert_reply ChannelTest.push(first, "checkout_report", Map.put(payload, "path", "/local")),
                 :error

    assert_reply ChannelTest.push(first, "checkout_report", payload), :ok
    row = set(ctx.conn, ctx.project, a, true)["data"]["setProjectLocation"]
    assert row["ready"] and row["sequence"] == 1
    assert_reply ChannelTest.push(first, "checkout_report", payload), :ok
    assert set(ctx.conn, ctx.project, a, true)["data"]["setProjectLocation"] == row

    other = create_user(%{email: "other@example.com", username: "other"})
    {foreign, _} = enroll(other, location_id: b.location_id)

    assert_reply ChannelTest.push(
                   elem(enroll(other, location_id: a.location_id), 1),
                   "checkout_report",
                   payload
                 ),
                 :error

    assert %{"errors" => [_]} =
             set(authenticate(build_conn(), other), ctx.project, foreign, false)

    result =
      graphql(
        ctx.conn,
        "{ project(id: \"#{ctx.project.id}\") { requireLocations locations { enabled ready } } }"
      )

    assert %{"requireLocations" => false, "locations" => rows} = result["data"]["project"]
    assert Enum.sort(Enum.map(rows, & &1["ready"])) == [nil, true]
    assert Enum.all?(rows, & &1["enabled"])
  end

  test "mixed fleets fail closed on adoption, denial, expiry and stale retries, then roll back",
       ctx do
    {legacy, old} = enroll(ctx.user, [])
    {daemon, channel} = enroll(ctx.user, location_id: Ecto.UUID.generate())

    {:ok, task} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
        title: "Legacy",
        workspace: %{daemon_id: legacy.id, worktree_path: "/legacy"}
      })

    assert {:ok, _} = Placement.resolve_for_dispatch(task)
    assert_reply ChannelTest.push(old, "heartbeat", %{}), :ok
    adopt(ctx.conn, ctx.project, true)
    assert {:error, _} = Placement.resolve_for_dispatch(task)

    generation =
      set(ctx.conn, ctx.project, daemon, true)["data"]["setProjectLocation"]["generation"]

    payload = report(ctx.project, generation)
    assert_reply ChannelTest.push(old, "checkout_report", payload), :error
    assert {:error, _} = Placement.execution_daemon(task, daemon.id)
    assert_reply ChannelTest.push(channel, "checkout_report", payload), :ok
    assert {:ok, _} = Placement.execution_daemon(task, daemon.id)
    {:ok, unassigned} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Queue"})
    multi = Placement.append_queue_assignment(Ecto.Multi.new(), :placement, unassigned)
    assert {:ok, %{{:placement, :task} => %{workspace: workspace}}} = Repo.transaction(multi)
    assert workspace.daemon_id == daemon.id
    Repo.update_all(ProjectLocation, set: [reported_at: DateTime.add(DateTime.utc_now(), -301)])
    assert_reply ChannelTest.push(channel, "checkout_report", payload), :ok
    assert {:error, _} = Placement.execution_daemon(task, daemon.id)
    assert {:error, _, _, _} = Repo.transaction(multi)
    denial = %{payload | "ready" => false, "sequence" => 2, "revision" => nil}
    assert_reply ChannelTest.push(channel, "checkout_report", denial), :ok
    assert_reply ChannelTest.push(channel, "checkout_report", payload), :error
    assert {:error, _} = Placement.execution_daemon(task, daemon.id)

    assert %{"enabled" => false, "ready" => nil} =
             set(ctx.conn, ctx.project, daemon, false)["data"]["setProjectLocation"]

    retry = %{payload | "sequence" => 3}
    assert_reply ChannelTest.push(channel, "checkout_report", retry), :error
    assert_reply ChannelTest.push(channel, "project_locations", %{}), :ok, %{locations: []}
    set(ctx.conn, ctx.project, daemon, true)
    assert_reply ChannelTest.push(channel, "checkout_report", retry), :error
    assert {:error, _} = Placement.execution_daemon(task, daemon.id)
    adopt(ctx.conn, ctx.project, false)
    assert {:ok, restored} = Placement.resolve_for_dispatch(task)
    assert restored.workspace == task.workspace
  end
end
