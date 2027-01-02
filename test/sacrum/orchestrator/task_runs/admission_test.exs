defmodule Sacrum.Orchestrator.TaskRuns.AdmissionTest do
  use Sacrum.DataCase, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog
  import Sacrum.OrchestratorFixtures, except: [create_task: 3]

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator
  alias Sacrum.Orchestrator.{Scheduler, TaskRegistry, TaskRunPlacement}
  alias Sacrum.Orchestrator.TaskRuns.{Admission, Root}
  alias Sacrum.Repo.Schemas.{Daemon, Task, TaskRun}

  @diagnosis """
  status admissionDiagnosis {
    code category assignedDaemonId assignedLocationId expectedDaemonId expectedLocationId
    pinnedLocationId blockerTaskIds nextAction automaticRetry recordedAt
  }
  """

  setup do
    user = create_user()
    project = create_project(user)
    {waiting, _} = linear_workflow_fixture(user, project, [%{"step_type" => "wait_children"}])
    {work, _} = linear_workflow_fixture(user, project, [%{"name" => "Work"}])

    ctx = %{user: user, project: project, waiting: waiting, work: work}
    Map.merge(ctx, %{mac: enroll(user), omarchy: enroll(user)})
  end

  describe "a Mac epic with a ticket on Omarchy and root affinity" do
    setup ctx do
      previous = Application.fetch_env!(:sacrum, :distributed_tickets)
      on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)
      Application.put_env(:sacrum, :distributed_tickets, false)

      epic = task(ctx, %{level: "epic", workspace: %{daemon_id: ctx.mac.id}}, ctx.waiting)
      ticket = task(ctx, %{parent_id: epic.id, workspace: %{daemon_id: ctx.omarchy.id}})
      successor = task(ctx, %{parent_id: epic.id, depends_on_ids: [ticket.id]})
      {:ok, _} = Sacrum.Repo.TaskDependencies.add_dependency(successor, ticket)

      log =
        capture_log(fn ->
          assert :ok = Scheduler.schedule_task(%{id: epic.id})
          settle(epic)
          settle(ticket)
        end)

      Map.merge(ctx, %{epic: epic, ticket: ticket, successor: successor, log: log})
    end

    test "keeps one actionable diagnosis through restarts and scans", ctx do
      assert diagnoses_logged(ctx.log) == 1
      diagnosis = query_diagnosis(ctx, ctx.ticket)

      assert %{
               "code" => "child_daemon_conflict",
               "category" => "OWNER_CONFLICT",
               "blockerTaskIds" => [],
               "automaticRetry" => false,
               "nextAction" => "Stop this run and start the task on its own" <> _
             } = diagnosis

      assert {diagnosis["assignedDaemonId"], diagnosis["assignedLocationId"]} ==
               {ctx.omarchy.id, ctx.omarchy.location_id}

      assert {diagnosis["expectedDaemonId"], diagnosis["expectedLocationId"]} ==
               {ctx.mac.id, ctx.mac.location_id}

      ticket_run = run(ctx.ticket)
      assert is_nil(ticket_run.latest_step_execution_id)

      assert {[], ""} =
               placements(ctx.ticket, fn ->
                 for _ <- 1..3 do
                   {:ok, restarted} = GenServer.start_link(Scheduler, [])
                   send(restarted, :recover_runs)
                   :sys.get_state(restarted)
                   GenServer.stop(restarted)
                 end
               end)

      assert run(ctx.ticket) == ticket_run
    end

    test "a blocked successor names its dependency", ctx do
      ticket_id = ctx.ticket.id

      assert %{"category" => "DEPENDENCY", "blockerTaskIds" => [^ticket_id]} =
               query_diagnosis(ctx, ctx.successor)

      another = task(ctx, %{})
      {:ok, _} = Sacrum.Repo.TaskDependencies.add_dependency(ctx.successor, another)
      scan()
      assert query_diagnosis(ctx, ctx.successor)["blockerTaskIds"] == [ticket_id, another.id]

      complete(ctx.ticket)
      scan()
      assert query_diagnosis(ctx, ctx.successor)["blockerTaskIds"] == [another.id]
    end

    test "an operator retry checks once and never executes", ctx do
      before = run(ctx.ticket)

      {checks, log} =
        placements(ctx.ticket, fn ->
          assert {:ok, %{data: %{"runWorkflow" => %{"id" => id}}}} =
                   graphql(ctx, ~s(mutation { runWorkflow(taskId: "#{ctx.ticket.id}"\) { id } }))

          assert id == before.id
          settle(ctx.ticket)
          scan()
        end)

      assert length(checks) == 1
      assert log == ""
      assert run(ctx.ticket) == before
      assert executions_for_task(ctx.ticket.id) == []
    end

    test "moving the epic admits the ticket once", ctx do
      assert {:ok, :stopped} = Orchestrator.stop_run(run(ctx.epic).id)

      assert {:ok, _} =
               Accounts.Tasks.update(ctx.epic, %{
                 workspace: %{daemon_id: ctx.omarchy.id, worktree_path: "/omarchy"}
               })

      subscribe_to_dispatch(ctx.ticket)

      {checks, _} =
        placements(ctx.ticket, fn ->
          scan()
          scan()
          finish_dispatch(ctx.ticket)
        end)

      assert length(checks) == 1
      assert [%{id: id}] = executions_for_task(ctx.ticket.id)
      assert %{admission_diagnosis: nil, latest_step_execution_id: ^id} = run(ctx.ticket)
      assert query_diagnosis(ctx, ctx.ticket) == nil
    end

    test "a stopped run has nothing to act on", ctx do
      assert {:ok, :stopped} = Orchestrator.stop_run(run(ctx.ticket).id)
      [stopped] = Repo.all(from r in TaskRun, where: r.task_id == ^ctx.ticket.id)

      assert {:ok, %{data: %{"taskRun" => %{"status" => "stopped", "admissionDiagnosis" => nil}}}} =
               graphql(ctx, ~s({ taskRun(id: "#{stopped.id}"\) { #{@diagnosis} } }))
    end
  end

  test "a transient failure is logged once, retried every scan and cleared on admission", ctx do
    {_epic, ticket, run} = start_tree(ctx, %{})
    SacrumWeb.Endpoint.subscribe("daemon:" <> ctx.mac.id)
    require_locations(ctx, true)

    {checks, log} =
      placements(ticket, fn ->
        for _ <- 1..3 do
          scan()
          settle(ticket)
        end
      end)

    assert length(checks) == 3
    assert diagnoses_logged(log) == 1
    refute log =~ "[error]"

    assert %{"code" => "checkout_not_ready", "category" => "MISSING_EVIDENCE"} =
             diagnosis = query_diagnosis(ctx, ticket)

    assert diagnosis["automaticRetry"]

    require_locations(ctx, false)
    scan()
    finish_dispatch(ticket)
    assert %{admission_diagnosis: nil} = Repo.reload!(run)
  end

  test "a failed root check is recorded and stays recoverable", ctx do
    root = task(ctx, %{workspace: %{daemon_id: ctx.mac.id}})
    run = create_task_run(ctx.user, root, %{status: :queued})
    set_status(ctx.mac, "pending")

    log = capture_log(fn -> for _ <- 1..3, do: scan() end)
    assert diagnoses_logged(log) == 1
    refute log =~ "[error]"

    assert %{code: "daemon_not_enrolled", assigned_daemon_id: assigned} =
             Repo.reload!(run).admission_diagnosis

    assert assigned == ctx.mac.id
    subscribe_to_dispatch(root)
    set_status(ctx.mac, "active")
    scan()
    finish_dispatch(root)
  end

  test "a pin away from the tree's location is an owner conflict", ctx do
    {_epic, ticket, run} = start_tree(ctx, %{pinned_location_id: ctx.omarchy.location_id})

    capture_log(fn ->
      scan()
      settle(ticket)
    end)

    assert %{code: "pinned_location_conflict"} =
             diagnosis = Repo.reload!(run).admission_diagnosis

    assert diagnosis.pinned_location_id == ctx.omarchy.location_id
    assert diagnosis.expected_location_id == ctx.mac.location_id
  end

  test "each admission reason reports its category", ctx do
    {_epic, _ticket, run} = start_tree(ctx, %{})

    for {reason, category} <- [
          {:workspace_required, "OWNER_CONFLICT"},
          {:resources_unknown, "MISSING_EVIDENCE"},
          {:missing_capability, "MISSING_EVIDENCE"},
          {:daemon_unavailable, "HEALTH"},
          {:location_offline, "HEALTH"},
          {:location_draining, "HEALTH"},
          {:location_degraded, "HEALTH"},
          {:location_saturated, "CAPACITY"},
          {:insufficient_resources, "CAPACITY"},
          {{:child_placement_rejected, :detail}, "INTERNAL"}
        ] do
      capture_log(fn -> Admission.record(Repo.reload!(run), reason) end)
      diagnosis = query_diagnosis(ctx, %{id: run.task_id})
      assert diagnosis["category"] == category
      assert diagnosis["automaticRetry"] == (category != "OWNER_CONFLICT")
    end
  end

  test "retrying an unassigned child leaves placement to its tree", ctx do
    {_epic, ticket, run} = start_tree(ctx, %{})
    assert {:ok, %{id: id}} = Root.get_or_create(ticket)
    assert id == run.id
    assert Task.workspace_daemon(Repo.reload!(ticket)) == nil
  end

  test "late failures cannot overwrite a newer cursor or a completed dependency", ctx do
    {_epic, ticket, run} = start_tree(ctx, %{})
    blocker = task(ctx, %{})
    {:ok, _} = Sacrum.Repo.TaskDependencies.add_dependency(ticket, blocker)
    complete(blocker)

    assert :ok = Admission.record(run, {:blocked, [blocker.id]})
    assert Repo.reload!(run) == run

    {:ok, executing} = Accounts.TaskRuns.update(run, %{status: :executing})
    assert :ok = Admission.record(run, :daemon_unavailable)
    assert Repo.reload!(executing) == executing
  end

  property "recovery never holds a run that placement would admit", ctx do
    state =
      fixed_map(%{
        epic: member_of([:mac, :omarchy]),
        ticket: member_of([nil, :mac, :omarchy]),
        pin: member_of([nil, :mac, :omarchy]),
        mac: member_of(["active", "pending"]),
        omarchy: member_of(["active", "pending"])
      })

    check all(distributed <- boolean(), before <- state, later <- state, max_runs: 100) do
      for name <- [:mac, :omarchy], do: set_status(ctx[name], "active")
      {epic, ticket, run} = start_tree(ctx, %{}, distributed)
      put_state(ctx, epic, ticket, before)

      with {:error, _} <- resolve(ticket, run) do
        capture_log(fn -> Admission.attempt(run, fn -> resolve(ticket, run) end) end)
        run = Repo.reload!(run)
        held? = not Admission.recheck?(run)

        # Without a change a held run fails again.
        if held?, do: assert({:error, _} = resolve(ticket, run))

        put_state(ctx, epic, ticket, later)
        recheck? = Admission.recheck?(run)
        if match?({:ok, _, _}, resolve(ticket, run)), do: assert(recheck?)
      end
    end
  end

  # Scenario

  defp start_tree(ctx, attrs, distributed \\ false) do
    epic = task(ctx, %{level: "epic", workspace: %{daemon_id: ctx.mac.id}}, ctx.waiting)
    root = create_task_run(ctx.user, epic, %{status: :waiting})
    Repo.update!(Ecto.Changeset.change(root, distributed_tickets: distributed))
    ticket = task(ctx, Map.put(attrs, :parent_id, epic.id))

    run =
      create_task_run(ctx.user, ticket, %{
        status: :queued,
        parent_task_run_id: root.id,
        root_task_run_id: root.id
      })

    {epic, ticket, Repo.reload!(run)}
  end

  defp put_state(ctx, epic, ticket, state) do
    for name <- [:mac, :omarchy], do: set_status(ctx[name], state[name])
    assign(epic, ctx[state.epic])
    assign(ticket, state.ticket && ctx[state.ticket])
    pin = state.pin && ctx[state.pin].location_id
    Repo.update!(Ecto.Changeset.change(Repo.reload!(ticket), pinned_location_id: pin))
  end

  defp assign(task, daemon) do
    workspace = daemon && %{daemon_id: daemon.id}
    Repo.update!(Task.update_changeset(Repo.reload!(task), %{workspace: workspace}))
  end

  defp resolve(ticket, run), do: TaskRunPlacement.resolve_admission_options(ticket, run)

  defp task(ctx, attrs, workflow \\ nil) do
    attrs = Map.merge(%{title: "Work", level: "ticket"}, Map.delete(attrs, :depends_on_ids))
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, attrs)
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow || ctx.work)
    task
  end

  defp enroll(user) do
    {:ok, daemon, token} = Accounts.Daemons.create(user.id)

    {:ok, daemon, _} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, token, location_id: Ecto.UUID.generate())

    :ok = Sacrum.TestWorkspace.connect_daemon(daemon.id, user.id)
    daemon
  end

  defp set_status(daemon, status) do
    Repo.update_all(from(d in Daemon, where: d.id == ^daemon.id), set: [status: status])
  end

  defp require_locations(ctx, required?) do
    Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.project), require_locations: required?))
  end

  defp complete(task),
    do: Repo.update!(Ecto.Changeset.change(task, completed_at: DateTime.utc_now()))

  # Observation

  defp scan, do: Scheduler.handle_info(:recover_runs, %{})

  defp settle(task),
    do: for({pid, _} <- Registry.lookup(TaskRegistry, task.id), do: await_exit(pid))

  defp finish_dispatch(task) do
    [{pid, _}] = Registry.lookup(TaskRegistry, task.id)
    await_dispatch(task, pid)
    :ok = :gen_statem.stop(pid)
  end

  defp run(task) do
    {:ok, run} = Repo.TaskRuns.fetch_active(conditions: [task_id: task.id])
    run
  end

  defp diagnoses_logged(log), do: length(String.split(log, "[Admission]")) - 1

  # Every placement check in any process locks the task for update.
  defp placements(task, fun) do
    handler = make_ref()
    test = self()
    {:ok, id} = Ecto.UUID.dump(task.id)

    observe = fn _, _, %{query: query, params: params}, _ ->
      if query =~ ~s(FROM "tasks") and query =~ "FOR UPDATE" and id in params and
           query =~ "project_id\" = ",
         do: send(test, {handler, query})
    end

    :telemetry.attach(handler, [:sacrum, :repo, :query], observe, nil)
    log = capture_log(fun)
    :telemetry.detach(handler)
    {drain(handler), log}
  end

  defp drain(handler) do
    receive do
      {^handler, query} -> [query | drain(handler)]
    after
      0 -> []
    end
  end

  defp query_diagnosis(ctx, task) do
    query = ~s({ activeRun(taskId: "#{task.id}"\) { #{@diagnosis} } })
    assert {:ok, %{data: %{"activeRun" => run}} = result} = graphql(ctx, query)
    refute result[:errors]
    run["admissionDiagnosis"]
  end

  defp graphql(ctx, query),
    do: Absinthe.run(query, SacrumWeb.Graphql.Schema, context: %{current_user: ctx.user})
end
