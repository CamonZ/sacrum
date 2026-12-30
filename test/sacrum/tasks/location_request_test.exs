defmodule Sacrum.Tasks.LocationRequestTest do
  use Sacrum.DataCase, async: false
  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.TaskRuns.Root
  alias Sacrum.Repo.Schemas.{Task, TaskRun}

  setup do
    {:ok, user} =
      Repo.Users.insert(%{
        email: "pin@example.com",
        username: "pin_test",
        password: "password123"
      })

    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Pins"})
    %{user: user, project: project, a: enroll(user), b: enroll(user)}
  end

  defp enroll(user) do
    {:ok, daemon, token} = Accounts.Daemons.create(user.id)

    {:ok, daemon, _} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: Ecto.UUID.generate())

    daemon
  end

  test "a disconnected pin never falls back, retries keep history and moves clear paths explicitly",
       c do
    :ok = Sacrum.TestWorkspace.connect_daemon(c.a.id, c.user.id)

    {:ok, task} =
      Accounts.Tasks.insert(c.user.id, c.project.id, %{
        title: "Pinned",
        pinned_location_id: c.b.location_id,
        placement_requirements: ["xcode"],
        worktree: "/b"
      })

    assert Task.workspace_daemon(task) == nil
    assert {:error, :daemon_unavailable} = Root.get_or_create(task)
    :ok = Sacrum.TestWorkspace.connect_daemon(c.b.id, c.user.id)
    assert {:ok, run} = Root.get_or_create(task)
    assert run.actual_location_id == c.b.location_id
    assert {:ok, retry} = Root.get_or_create(task)
    assert retry.id == run.id
    move = %{pinned_location_id: c.a.location_id, clear_workspace: true}
    assert {:error, :workspace_locked} = Accounts.Tasks.update(task, move)

    assert {:ok, _} =
             Accounts.TaskRuns.update(run, %{status: :failed, ended_at: DateTime.utc_now()})

    assert {:error, :worktree_decision_required} =
             Accounts.Tasks.update(task, %{pinned_location_id: c.a.location_id, title: "rollback"})

    assert Repo.reload!(task).title == "Pinned"
    assert {:ok, moved} = Accounts.Tasks.update(task, move)
    assert moved.workspace == nil
    assert moved.placement_requirements == ["xcode"]
    assert {:ok, next} = Root.get_or_create(moved)
    assert next.actual_location_id == c.a.location_id
    assert Task.workspace_worktree(Repo.reload!(task)) == nil
    assert Repo.get!(TaskRun, run.id).actual_location_id == c.b.location_id
  end

  test "legacy writes preserve ownership and serialize against a stale pin", c do
    {:ok, task} =
      Accounts.Tasks.insert(c.user.id, c.project.id, %{title: "Old", worktree: "/old"})

    :ok = Sacrum.TestWorkspace.connect_daemon(c.a.id, c.user.id)
    {:ok, run} = Root.get_or_create(task)

    results =
      [%{worktree: "/new"}, %{pinned_location_id: c.b.location_id}]
      |> Elixir.Task.async_stream(&Accounts.Tasks.update(task, &1))
      |> Enum.to_list()

    assert [{:ok, {:ok, _}}, {:ok, {:error, :workspace_locked}}] = results
    fresh = Repo.reload!(task)
    assert fresh.workspace.daemon_id == c.a.id
    assert fresh.workspace.worktree_path == "/new"
    assert fresh.pinned_location_id == nil
    assert {:ok, retry} = Root.get_or_create(task)
    assert retry.id == run.id
    assert retry.actual_location_id == c.a.location_id
  end

  test "GraphQL distinguishes omission from explicit automatic placement", c do
    query = fn mutation ->
      Absinthe.run("mutation { " <> mutation <> " }", SacrumWeb.Graphql.Schema,
        context: %{current_user: c.user}
      )
    end

    assert {:ok, %{data: %{"createTask" => %{"id" => id, "pinnedLocationId" => pin}}}} =
             query.(
               ~s|createTask(projectId: "#{c.project.id}", title: "Test", pinnedLocationId: "#{c.a.location_id}", placementRequirements: ["linux"]) { id pinnedLocationId }|
             )

    assert pin == c.a.location_id

    assert {:ok, %{data: %{"updateTask" => %{"pinnedLocationId" => ^pin}}}} =
             query.(~s|updateTask(id: "#{id}", title: "Old client") { pinnedLocationId }|)

    assert {:ok,
            %{
              data: %{
                "updateTask" => %{"pinnedLocationId" => nil, "placementRequirements" => ["linux"]}
              }
            }} =
             query.(
               ~s|updateTask(id: "#{id}", pinnedLocationId: null) { pinnedLocationId placementRequirements }|
             )

    assert {:ok, %{errors: [_ | _]}} =
             query.(
               ~s|updateTask(id: "#{id}", pinnedLocationId: "#{Ecto.UUID.generate()}") { id }|
             )
  end
end
