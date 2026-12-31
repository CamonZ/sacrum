defmodule Sacrum.Tasks.LocationAdmissionTest do
  use Sacrum.DataCase, async: false
  import Phoenix.ChannelTest
  @endpoint SacrumWeb.Endpoint
  alias Sacrum.{Accounts, DaemonConnectionRegistry}
  alias Sacrum.Orchestrator.{ExecutionPool, TaskRunPlacement}
  alias Sacrum.Orchestrator.TaskRuns.Root
  alias Sacrum.Repo.{ProjectLocations, Schemas.DaemonReport}
  alias Sacrum.Tasks.Placement

  setup do
    {:ok, user} =
      Repo.Users.insert(%{
        email: "fleet@example.com",
        username: "fleet_test",
        password: "password123"
      })

    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Fleet"})
    [linux, mac] = Enum.sort_by(for(_ <- 1..2, do: enroll(user, project)), & &1.id)
    %{user: user, project: project, mac: mac, linux: linux}
  end

  defp enroll(user, project) do
    {:ok, daemon, token} = Accounts.Daemons.create(user.id)

    {:ok, daemon, pair} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: Ecto.UUID.generate())

    {:ok, %{credential: credential}} =
      Repo.Daemons.authenticate_access(daemon.id, pair.access_token)

    :ok =
      DaemonConnectionRegistry.register(daemon.id, %{
        user_id: user.id,
        credential_id: credential.id,
        metrics: nil
      })

    {:ok, membership} = ProjectLocations.set(user.id, project.id, daemon.location_id, true)

    {:ok, _} =
      ProjectLocations.observe(daemon, project.id, membership.generation, %{
        ready: true,
        revision: String.duplicate("a", 40),
        sequence: 1
      })

    daemon
  end

  defp report(daemon, os, overrides \\ %{}) do
    caps =
      Map.merge(%{"tools" => %{"xcode" => true}, "providers" => %{"openai" => true}}, overrides)

    {:ok, parsed} = DaemonReport.parse(%{"os" => os, "capabilities" => caps})

    DaemonConnectionRegistry.update_metrics(
      daemon.id,
      DaemonReport.merge_metrics(parsed, nil, false, DateTime.utc_now())
    )
  end

  defp task(c, pin \\ nil) do
    {:ok, task} =
      Accounts.Tasks.insert(c.user.id, c.project.id, %{
        title: "Build",
        pinned_location_id: pin,
        placement_requirements: ["xcode", "provider:openai"]
      })

    task
  end

  test "queue and locked admission recheck live requirements without moving the owner", c do
    {:ok, _} = Accounts.Projects.update(c.project, %{require_capabilities: true})
    report(c.linux, "linux")
    report(c.mac, "macos")
    task = task(c)
    assert {:ok, run} = Root.get_or_create(task)
    assert run.actual_location_id == c.mac.location_id
    admit = fn -> TaskRunPlacement.resolve_admission_options(task, run) end
    assert {:ok, _, _} = admit.()
    report(c.mac, "macos", %{"providers" => %{}})
    assert {:error, :missing_capability} = admit.()
    report(c.mac, "macos", %{"draining" => true})
    assert {:error, :location_draining} = admit.()
    report(c.mac, "macos")
    metrics = DaemonConnectionRegistry.metrics(c.mac.id)

    DaemonConnectionRegistry.update_metrics(c.mac.id, %{
      metrics
      | last_seen_at: DateTime.add(DateTime.utc_now(), -100)
    })

    assert {:error, :location_offline} = admit.()
    report(c.mac, "macos")
    {:ok, _} = ProjectLocations.set(c.user.id, c.project.id, c.mac.location_id, false)
    assert {:error, :checkout_not_ready} = admit.()
    report(c.linux, "macos")
    DaemonConnectionRegistry.unregister(c.mac.id)
    assert {:error, :daemon_unavailable} = Root.get_or_create(task(c, c.mac.location_id))
    assert Repo.reload!(task).workspace.daemon_id == c.mac.id
  end

  test "revoked access cannot admit work through a still registered session", c do
    {:ok, _} = Accounts.Projects.update(c.project, %{require_capabilities: true})
    report(c.mac, "macos")
    pinned = task(c, c.mac.location_id)
    assert {:ok, _} = Placement.execution_daemon(pinned, c.mac.id)
    {:ok, _, _} = Accounts.Daemons.rotate(c.user.id, c.mac.id)
    assert [_] = DaemonConnectionRegistry.lookup(c.mac.id)
    assert {:error, _} = Root.get_or_create(pinned)
    assert Repo.reload!(pinned).workspace == nil
  end

  test "legacy UUID selection, adoption and rollback preserve one reservation and run", c do
    task = task(c)
    {:ok, run} = Root.get_or_create(task)
    assert run.actual_daemon_id == c.linux.id
    {:ok, _} = Accounts.Daemons.set_max_concurrency(c.user.id, c.linux.id, 1)
    opts = [daemon_id: c.linux.id, daemon_max_concurrency: 1, attempt_id: run.id]
    {:ok, slot} = ExecutionPool.request_slot(self(), 1000, opts)
    {:ok, project} = Accounts.Projects.update(c.project, %{require_capabilities: true})
    report(c.mac, "macos")
    report(c.linux, "macos")
    pinned = task(c, c.linux.location_id)
    assert {:error, :location_saturated} = Root.get_or_create(pinned)
    assert Repo.reload!(pinned).workspace == nil
    assert {:ok, other} = Root.get_or_create(task(c))
    assert other.actual_daemon_id == c.mac.id
    assert {:ok, _} = Placement.execution_daemon(task, c.linux.id, :reserved)

    ref =
      ExecutionPool.request_slot_async(
        self(),
        Keyword.put(opts, :attempt_id, Ecto.UUID.generate())
      )

    {:ok, _} = Accounts.Projects.update(project, %{require_capabilities: false})
    assert {:ok, retry} = Root.get_or_create(task)
    assert retry.id == run.id
    assert {:ok, ^slot} = ExecutionPool.request_slot(self(), 1000, opts)
    assert ExecutionPool.pool_status().in_use_by_daemon[c.linux.id] == 1
    refute_received {:execution_slot, ^ref, _}
    :ok = ExecutionPool.release_slot(slot)
    assert_receive {:execution_slot, ^ref, {:ok, next}}
    :ok = ExecutionPool.release_slot(next)
  end

  test "reconnect waits for the configured inference provider and replays a pending ID once", c do
    Process.flag(:trap_exit, true)
    {:ok, daemon, token} = Accounts.Daemons.create(c.user.id)

    {:ok, daemon, pair} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: Ecto.UUID.generate())

    {:ok, membership} = ProjectLocations.set(c.user.id, c.project.id, daemon.location_id, true)

    {:ok, _} =
      ProjectLocations.observe(daemon, c.project.id, membership.generation, %{
        ready: true,
        revision: String.duplicate("b", 40),
        sequence: 1
      })

    {:ok, workflow} = Accounts.Workflows.insert(c.user.id, c.project.id, %{name: "Inference"})

    {:ok, step} =
      Accounts.WorkflowSteps.insert(
        c.user.id,
        workflow_step_attrs(%{
          "name" => "Infer",
          "step_order" => 1,
          "workflow_id" => workflow.id,
          "project_id" => c.project.id,
          "config" => %{"prompt" => "Build", "agent_config" => %{"provider" => "openai"}}
        })
      )

    {:ok, task} =
      Accounts.Tasks.insert(c.user.id, c.project.id, %{
        title: "Inference",
        workflow_id: workflow.id,
        workspace: %{daemon_id: daemon.id}
      })

    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    {:ok, run} = Root.get_or_create(task)

    {:ok, execution} =
      Sacrum.Orchestrator.ExecutionDispatcher.create_and_dispatch(
        Repo.Tasks.preload_for_rendering(task),
        Repo.preload(step, :workflow),
        run
      )

    {:ok, _} = Accounts.Projects.update(c.project, %{require_capabilities: true})

    {:ok, socket} =
      connect(SacrumWeb.UserSocket, %{
        "daemon_id" => daemon.id,
        "access_token" => pair.access_token
      })

    {:ok, _, channel} = subscribe_and_join(socket, "daemon:#{daemon.id}")

    assert_reply push(channel, "report", %{
                   "os" => "macos",
                   "capabilities" => %{"tools" => %{"xcode" => true}}
                 }),
                 :ok

    refute_push "run_step", _
    id = execution.id
    payload = %{"capabilities" => %{"providers" => %{"openai" => true}}}
    assert_reply push(channel, "report", payload), :ok
    assert_push "run_step", %{id: ^id}
    assert_reply push(channel, "report", payload), :ok
    refute_push "run_step", _
    assert_reply push(channel, "report", %{"capabilities" => %{}}), :ok
    assert {:error, :missing_capability} = Placement.execution_daemon(task, daemon.id)
  end

  test "admission follows the shared capability name fixture", c do
    {:ok, _} = Accounts.Projects.update(c.project, %{require_capabilities: true})
    task = task(c, c.mac.location_id)

    for fixture <- capability_name_fixtures() do
      parsed =
        DaemonReport.parse(%{"os" => "macos", "capabilities" => fixture["reported"]})

      case fixture["normalized"] do
        nil ->
          assert parsed == {:error, :invalid_report}, fixture["name"]

        normalized ->
          assert {:ok, report} = parsed
          assert report.capabilities == normalized, fixture["name"]

          DaemonConnectionRegistry.update_metrics(
            c.mac.id,
            DaemonReport.merge_metrics(report, nil, false, DateTime.utc_now())
          )

          for {requirement, satisfied?} <- fixture["requirements"] do
            result =
              Placement.execution_daemon(
                %{task | placement_requirements: [requirement]},
                c.mac.id
              )

            assert result != {:error, :missing_capability} == satisfied?,
                   "#{fixture["name"]}: #{requirement} gave #{inspect(result)}"
          end
      end
    end
  end

  defp capability_name_fixtures do
    "../../support/fixtures/capability_names.json"
    |> Path.expand(__DIR__)
    |> File.read!()
    |> Jason.decode!()
  end

  test "extended reports reject malformed readiness and drain values" do
    for caps <- [
          %{"tools" => %{"xcode" => 1}},
          %{"draining" => "yes"},
          %{"providers" => ["openai"]}
        ] do
      assert {:error, :invalid_report} = DaemonReport.parse(%{"capabilities" => caps})
    end
  end
end
