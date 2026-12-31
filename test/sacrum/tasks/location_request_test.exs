defmodule Sacrum.Tasks.LocationRequestTest do
  use Sacrum.DataCase, async: false
  use ExUnitProperties
  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.TaskRuns.Root
  alias Sacrum.Repo.Schemas.{Project, Task, TaskRun}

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

  property "every insert arity rejects invalid placement without persisting anything", c do
    project = Repo.reload!(c.project)

    for {expected, request} <- rejected_requests(c) do
      check all(attrs <- request, max_runs: 25) do
        attrs = Map.put(attrs, :title, "Rejected")

        results = [
          Repo.Tasks.insert(project, attrs),
          Repo.Tasks.insert(project.id, c.user.id, attrs),
          Accounts.Tasks.insert(project, attrs),
          Accounts.Tasks.insert(c.user.id, project.id, attrs)
        ]

        for result <- results do
          assert {:error, reason} = result
          assert rejection(reason) == expected
        end

        refute Repo.exists?(Task)
        assert Repo.get!(Project, project.id) == project
      end
    end
  end

  test "inserting by project id alone returns placement errors without persisting", c do
    for {expected, attrs} <- [
          {:daemon_not_found, %{pinned_location_id: "not-a-uuid"}},
          {:invalid_workspace, %{clear_workspace: true, worktree: "/tmp/rejected"}}
        ] do
      assert {:error, ^expected} =
               Repo.Tasks.insert(c.project.id, Map.put(attrs, :title, "Rejected"))
    end

    refute Repo.exists?(Task)
  end

  # Each generator builds requests whose rejection is known by construction.
  defp rejected_requests(c) do
    pin = constant(c.a.location_id)
    path = string(:alphanumeric, min_length: 1)
    requirements = list_of(string(:alphanumeric, min_length: 1), max_length: 3)

    # Blank strings are dropped by casting, so only non-string values are rejected.
    invalid_requirements =
      one_of([
        path,
        map({requirements, one_of([integer(), constant(nil)]), requirements}, fn
          {before, invalid, rest} -> before ++ [invalid | rest]
        end)
      ])

    # The prefix keeps generated pins from casting as UUIDs.
    malformed_pin = map(path, &("bad-" <> &1))
    unknown_pin = map(binary(length: 16), &Ecto.UUID.load!/1)

    [
      {:daemon_not_found,
       fixed_map(%{
         pinned_location_id: one_of([malformed_pin, unknown_pin]),
         placement_requirements: one_of([requirements, invalid_requirements])
       })},
      {:invalid_workspace,
       bind(member_of([:worktree, :workspace]), fn key ->
         value = if key == :worktree, do: path, else: fixed_map(%{worktree_path: path})

         fixed_map(%{
           key => value,
           clear_workspace: constant(true),
           pinned_location_id: one_of([pin, malformed_pin, constant(nil)])
         })
       end)},
      {:worktree_decision_required,
       fixed_map(%{
         pinned_location_id: pin,
         placement_requirements: requirements,
         workspace: fixed_map(%{daemon_id: constant(c.b.id), worktree_path: path})
       })},
      {[:placement_requirements],
       fixed_map(%{
         pinned_location_id: one_of([pin, constant(nil)]),
         placement_requirements: invalid_requirements
       })}
    ]
  end

  defp rejection(%Ecto.Changeset{valid?: false} = changeset),
    do: changeset |> errors_on() |> Map.keys()

  defp rejection(reason), do: reason
end
