defmodule SacrumWeb.RunObservationTest do
  use SacrumWeb.ConnCase, async: false
  import Phoenix.ChannelTest
  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.TaskRuns.Root
  alias Sacrum.Repo
  alias SacrumWeb.{ProjectChannel, UserSocket}

  defp socket_for(user) do
    {:ok, token, _} = Sacrum.Auth.create_api_token(user)
    {:ok, socket} = Phoenix.ChannelTest.connect(UserSocket, %{"token" => token})
    socket
  end

  setup do
    user = create_user()
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Observed"})
    {:ok, workflow} = Accounts.Workflows.insert(user.id, project.id, %{name: "Delivery"})
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Observed"})
    task = Repo.update!(Ecto.Changeset.change(task, workflow_id: workflow.id))

    %{
      user: user,
      project: project,
      task: task,
      topic: "project:#{project.id}",
      conn: authenticate(build_conn(), user)
    }
  end

  defp query(c, text) do
    result = c.conn |> post("/graphql", %{query: text}) |> json_response(200)
    refute result["errors"]
    result["data"]
  end

  defp history(c, cursor \\ "") do
    query(c, """
    { projectRunHistory(projectId: "#{c.project.id}", includeCompleted: true, limit: 1 #{cursor}) {
      entries { taskRun { id updatedAt status actualLocationId actualDaemonId }
        request { pinnedLocationId placementRequirements }
        checkout { locationId ready sequence } }
    }}
    """)["projectRunHistory"]["entries"]
  end

  test "opt-in observer recovers a finished attempt after disconnect and reassignment", c do
    {:ok, daemon, token} = Accounts.Daemons.create(c.user.id)
    location = Ecto.UUID.generate()

    {:ok, daemon, _} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: location)

    :ok = Sacrum.TestWorkspace.connect_daemon(daemon.id, c.user.id)
    {:ok, membership} = Accounts.ProjectLocations.set(c.user.id, c.project.id, location, true)

    {:ok, _} =
      Accounts.ProjectLocations.report(daemon, %{
        "project_id" => c.project.id,
        "generation" => membership.generation,
        "ready" => true,
        "sequence" => 1,
        "revision" => String.duplicate("a", 40)
      })

    {:ok, task} =
      Accounts.Tasks.update(c.task, %{
        pinned_location_id: location,
        placement_requirements: ["git"]
      })

    {:ok, run} = Root.get_or_create(task)
    {:ok, _, observer} = subscribe_and_join(socket_for(c.user), c.topic, %{"run_projection" => 2})
    ProjectChannel.broadcast_task_updated(c.project.id, task)

    assert_push "task_updated", %{
      schema_version: 2,
      placement: %{pinned_location_id: ^location, placement_requirements: ["git"]}
    }

    ProjectChannel.broadcast_task_run_created(c.project.id, run)

    assert_push "task_run_created", %{
      schema_version: 2,
      placement: %{
        actual_location_id: ^location,
        pinned_location_id: ^location,
        checkout: %{ready: true}
      }
    }

    refute_push "task_run_created", _
    Process.unlink(observer.channel_pid)
    ref = leave(observer)
    assert_reply ref, :ok

    {:ok, step} =
      Accounts.StepExecutions.insert(c.user.id, %{
        task_id: task.id,
        task_run_id: run.id,
        project_id: c.project.id,
        workflow_id: task.workflow_id,
        step_name: "Run",
        status: "completed"
      })

    now = DateTime.utc_now()
    log_id = Ecto.UUID.generate()

    Repo.insert_all(Sacrum.Repo.Schemas.SessionLog, [
      %{
        id: log_id,
        user_id: c.user.id,
        project_id: c.project.id,
        step_execution_id: step.id,
        content: "{}",
        format: "harness",
        logical_key: "harness:observed",
        item_started_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    {:ok, done} =
      Accounts.TaskRuns.update(run, %{status: :completed, ended_at: DateTime.utc_now()})

    ProjectChannel.broadcast_task_run_updated(c.project.id, done)
    {:ok, _} = Accounts.Tasks.update(task, %{pinned_location_id: nil, clear_workspace: true})

    {:ok, %{artifact: artifact}} =
      Accounts.Artifacts.create_and_link(
        c.user.id,
        c.project.id,
        %{filename: "out.txt", body: "result"},
        %{subject_type: "task_run", subject_id: run.id}
      )

    {:ok, _, rejoined} = subscribe_and_join(socket_for(c.user), c.topic, %{"run_projection" => 2})
    refute_push "task_run_updated", _
    assert [entry] = history(c)
    assert entry["taskRun"]["id"] == run.id
    assert entry["taskRun"]["status"] == "completed"
    assert entry["taskRun"]["actualLocationId"] == location
    assert entry["taskRun"]["actualDaemonId"] == daemon.id
    assert entry["request"] == %{"pinnedLocationId" => nil, "placementRequirements" => ["git"]}
    assert entry["checkout"] == %{"locationId" => location, "ready" => true, "sequence" => 1}
    assert [^entry] = history(c)

    logs =
      query(
        c,
        ~s|{ taskRunLogHistory(taskRunId: "#{run.id}") { taskRun { actualLocationId } entries { sessionLog { id } } } }|
      )

    assert logs["taskRunLogHistory"] == %{
             "taskRun" => %{"actualLocationId" => location},
             "entries" => [%{"sessionLog" => %{"id" => log_id}}]
           }

    data = query(c, ~s|{ taskRun(id: "#{run.id}") { artifactLinks { artifactId } } }|)
    assert data["taskRun"]["artifactLinks"] == [%{"artifactId" => artifact.id}]

    Process.unlink(rejoined.channel_pid)
    ref = leave(rejoined)
    assert_reply ref, :ok
    {:ok, _, _} = subscribe_and_join(socket_for(c.user), c.topic)
    ProjectChannel.broadcast_task_run_updated(c.project.id, done)
    assert_push "task_run_updated", %{schema_version: 1, status: "completed"} = legacy
    refute Map.has_key?(legacy, :placement)

    assert query(c, ~s|{ taskRun(id: "#{run.id}") { id status } }|)["taskRun"] == %{
             "id" => run.id,
             "status" => "completed"
           }
  end

  test "legacy and upgraded joins share authorization and page past unknown identities", c do
    other = create_user(%{email: "other@example.com", username: "other"})

    assert {:error, %{reason: "not found"}} =
             subscribe_and_join(socket_for(other), c.topic, %{"run_projection" => 2})

    {:ok, old} =
      Accounts.TaskRuns.insert(c.user.id, c.project.id, c.task.id, %{status: :completed})

    {:ok, run} =
      Accounts.TaskRuns.insert(c.user.id, c.project.id, c.task.id, %{status: :executing})

    {:ok, _, _} = subscribe_and_join(socket_for(c.user), c.topic)
    {:ok, _, _} = subscribe_and_join(socket_for(c.user), c.topic, %{"run_projection" => 2})
    ProjectChannel.broadcast_task_run_updated(c.project.id, run)
    assert_push "task_run_updated", %{schema_version: 1} = legacy
    refute Map.has_key?(legacy, :placement)

    assert_push "task_run_updated", %{
      schema_version: 2,
      placement: %{actual_location_id: nil, checkout: nil}
    }

    refute_push "task_run_updated", _
    [%{"taskRun" => first}] = history(c)
    assert first["id"] == run.id
    cursor = ~s|, afterId: "#{run.id}", afterUpdatedAt: "#{first["updatedAt"]}"|

    assert [%{"taskRun" => %{"actualLocationId" => nil, "id" => id}, "checkout" => nil}] =
             history(c, cursor)

    assert id == old.id
  end
end
