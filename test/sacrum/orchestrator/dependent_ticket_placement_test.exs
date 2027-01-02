defmodule Sacrum.Orchestrator.DependentTicketPlacementTest do
  @moduledoc """
  Tickets that depend on each other's work across two machines, through real
  orchestration under the default rollout. See `docs/placement-contract.md`.
  """

  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures, only: [executions_for_task: 1, linear_workflow_fixture: 3]
  import Sacrum.TicketFleet

  alias Phoenix.Socket.Message
  alias Sacrum.{Accounts, Peers}
  alias Sacrum.Repo.TaskRuns

  @revision String.duplicate("b", 40)
  @checked_out String.duplicate("a", 40)

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)
    unset()
    fleet()
  end

  describe "unpublished work" do
    test "keeps the dependent on the producing machine while an independent ticket runs", ctx do
      epic = epic(ctx)
      a = ticket(ctx, epic, ctx.omarchy)
      b = ticket(ctx, epic)
      c = ticket(ctx, epic, ctx.mac)
      depend(ctx, b, a)
      root = start(ctx, epic)

      first = await_commands(2)
      assert owners(first) == %{a.id => ctx.omarchy.id, c.id => ctx.mac.id}
      recover()
      assert %{code: "blocked", blocker_task_ids: [blocker]} = run(b).admission_diagnosis
      assert blocker == a.id

      # C never finishes first, so B cannot be waiting for it.
      complete(ctx, first[a.id])
      second = await_commands(1)
      assert owners(second) == %{b.id => ctx.omarchy.id}

      complete(ctx, second[b.id])
      complete(ctx, first[c.id])
      await(fn -> Repo.reload!(root).status == :completed end)
      for task <- [a, b, c], do: assert([_] = executions_for_task(task.id))
      assert_only_run_steps()
    end

    test "waits with an actionable reason while its machine is away", ctx do
      {_, a, b} = finished_dependency(ctx, nil, disconnect: true)

      await_diagnosis(b, [
        "task:#{a.id} unpublished work (on location #{ctx.omarchy.location_id})"
      ])

      assert run(b).actual_daemon_id == nil
      assert Repo.reload!(b).workspace == nil

      Peers.online(%{ctx.omarchy | channel: nil})
      assert owners(await_commands(1)) == %{b.id => ctx.omarchy.id}
    end

    test "survives a restart and never moves a pinned dependent", ctx do
      {_, a, b} = finished_dependency(ctx, ctx.mac)
      unmet = ["task:#{a.id} unpublished work (on location #{ctx.omarchy.location_id})"]
      await_diagnosis(b, unmet)
      waiting = run(b)

      stop_orchestrators(ctx.user)
      for _ <- 1..3, do: recover()
      assert run(b) == waiting
      assert executions_for_task(b.id) == []
      refute_received %Message{event: "run_step"}

      assert diagnosis(ctx, b) == %{
               "code" => "dependency_inputs_unavailable",
               "category" => "MISSING_EVIDENCE",
               "automaticRetry" => true,
               "unmet" => unmet
             }

      assert [%{"reason" => "dependency_inputs_unavailable", "unmet" => ^unmet}] =
               decisions(ctx, b)

      # The owner can state that only the order matters.
      set_input(ctx, b, a, "CONTROL")
      assert owners(await_commands(1)) == %{b.id => ctx.mac.id}
    end
  end

  describe "a published revision" do
    test "starts the dependent once its machine proves access, and only once", ctx do
      {root, a, b} = finished_dependency(ctx, ctx.mac)
      publish(ctx, a, [@revision])
      await_diagnosis(b, ["task:#{a.id} revision:#{@revision} (not reported)"])
      assert required(ctx) == [@revision]

      # Another machine's evidence, and evidence lost in a disconnect, prove nothing.
      Peers.report_revisions(ctx.omarchy, ctx.project.id, [@revision])
      Peers.report_revisions(ctx.mac, ctx.project.id, [])
      await_diagnosis(b, ["task:#{a.id} revision:#{@revision} (missing)"])
      refute_received %Message{event: "run_step"}

      Peers.report_revisions(ctx.mac, ctx.project.id, [@revision])
      mac = Peers.online(Peers.disconnect(ctx.mac))
      await_diagnosis(b, ["task:#{a.id} revision:#{@revision} (not reported)"])

      Peers.report_revisions(mac, ctx.project.id, [@revision])
      commands = await_commands(1)
      assert owners(commands) == %{b.id => mac.id}

      complete(%{ctx | mac: mac}, commands[b.id])
      await(fn -> Repo.reload!(root).status == :completed end)
      assert [_] = executions_for_task(b.id)
      assert required(ctx) == []
      assert_only_run_steps()
    end

    test "is proven again before an unaccepted command is repeated, but not afterwards", ctx do
      {work, _} =
        linear_workflow_fixture(ctx.user, ctx.project, [
          %{"name" => "First"},
          %{"name" => "Second"},
          %{"step_type" => "finish"}
        ])

      {root, a, b} = finished_dependency(ctx, ctx.mac, workflow: work)
      publish(ctx, a, [@revision])
      Peers.report_revisions(ctx.mac, ctx.project.id, [@revision])
      sent = await_commands(1)

      mac = Peers.disconnect(ctx.mac)
      stop_orchestrators(ctx.user)
      mac = Peers.online(mac)
      recover()
      refute_received %Message{event: "run_step"}
      assert [%{status: "started"}] = executions_for_task(b.id)

      Peers.report_revisions(mac, ctx.project.id, [@revision])
      assert await_commands(1) == sent

      # Accepted work has its inputs, so losing the evidence no longer matters.
      Peers.report_revisions(mac, ctx.project.id, [])
      ctx = %{ctx | mac: mac}
      complete(ctx, sent[b.id])
      second = await_commands(1)
      assert owners(second) == %{b.id => mac.id}
      complete(ctx, second[b.id])
      await(fn -> Repo.reload!(root).status == :completed end)
    end

    test "is proven by the checkout of a daemon that cannot report revisions", ctx do
      {:ok, _} =
        Repo.ProjectLocations.set(ctx.user.id, ctx.project.id, ctx.mac.location_id, true)

      ctx = %{ctx | mac: Peers.online(Peers.disconnect(ctx.mac))}
      {_, a, b} = finished_dependency(ctx, ctx.mac)

      publish(ctx, a, [@revision])
      await_diagnosis(b, ["task:#{a.id} revision:#{@revision} (not reported)"])

      publish(ctx, a, [@checked_out])
      assert owners(await_commands(1)) == %{b.id => ctx.mac.id}
    end

    test "is withdrawn when the blocker runs again", ctx do
      a = task(ctx, "ticket", nil, ctx.work, on(ctx.omarchy))
      publish(ctx, a, [@revision])
      start(ctx, a)
      assert Repo.reload!(a).published_revisions == []

      epic = epic(ctx)
      child = ticket(ctx, epic, ctx.omarchy)
      publish(ctx, child, [@revision])
      start(ctx, epic)
      await(fn -> run(child) != nil end)
      assert Repo.reload!(child).published_revisions == []
    end
  end

  test "a control-only dependency starts elsewhere without any evidence", ctx do
    epic = epic(ctx)
    a = ticket(ctx, epic, ctx.omarchy)
    b = ticket(ctx, epic, ctx.mac)
    depend(ctx, b, a)
    set_input(ctx, b, a, "CONTROL")
    start(ctx, epic)

    commands = await_commands(1)
    recover()
    refute_received %Message{event: "run_step"}
    complete(ctx, commands[a.id])
    assert owners(await_commands(1)) == %{b.id => ctx.mac.id}
    assert_only_run_steps()
  end

  test "an artifact dependency waits for the named artifact on any machine", ctx do
    {_, a, b} = finished_dependency(ctx, ctx.mac)
    set_input(ctx, b, a, "ARTIFACT", "report")
    await_diagnosis(b, ["task:#{a.id} artifact:report (missing)"])

    {:ok, _} =
      Accounts.Artifacts.create_and_link(
        ctx.user.id,
        ctx.project.id,
        %{filename: "report.md", body: "done"},
        %{subject_type: "task", subject_id: a.id, logical_name: "report"}
      )

    assert owners(await_commands(1)) == %{b.id => ctx.mac.id}
  end

  test "fan-in waits until one machine can access every input", ctx do
    epic = epic(ctx)
    on_mac = ticket(ctx, epic, ctx.mac)
    on_omarchy = ticket(ctx, epic, ctx.omarchy)
    b = ticket(ctx, epic)
    depend(ctx, b, on_mac)
    depend(ctx, b, on_omarchy)
    start(ctx, epic)

    commands = await_commands(2)
    complete(ctx, commands[on_mac.id])
    recover()
    assert %{code: "blocked", blocker_task_ids: [pending]} = run(b).admission_diagnosis
    assert pending == on_omarchy.id

    complete(ctx, commands[on_omarchy.id])
    await(fn -> code(b) == "dependency_inputs_unavailable" end)
    assert Enum.all?(decisions(ctx, b), &(length(&1["unmet"]) == 1))

    publish(ctx, on_mac, [@revision])
    Peers.report_revisions(ctx.omarchy, ctx.project.id, [@revision])
    assert owners(await_commands(1)) == %{b.id => ctx.omarchy.id}
  end

  test "an epic's dependency protects its tickets wherever they are placed", ctx do
    first = epic(ctx)
    a = ticket(ctx, first, ctx.omarchy)
    root = start(ctx, first)
    complete(ctx, await_commands(1)[a.id])
    await(fn -> Repo.reload!(root).status == :completed end)

    second = task(ctx, "epic", nil, ctx.parent)
    b = ticket(ctx, second, ctx.mac)
    depend(ctx, second, first)

    # The work was done by a ticket of the first epic, not on the epic's own machine.
    assert start(ctx, second).actual_daemon_id == ctx.omarchy.id
    await(fn -> code(b) == "dependency_inputs_unavailable" end)

    publish(ctx, first, [@revision])
    Peers.report_revisions(ctx.mac, ctx.project.id, [@revision])
    assert owners(await_commands(1)) == %{b.id => ctx.mac.id}
  end

  describe "rollback" do
    test "keeps the protection of a distributed tree until it has drained", ctx do
      {root, a, b} = finished_dependency(ctx, ctx.mac)
      await(fn -> code(b) == "dependency_inputs_unavailable" end)

      disable()
      stop_orchestrators(ctx.user)
      recover()
      assert code(b) == "dependency_inputs_unavailable"
      assert TaskRuns.check_placement_downgrade() == {:error, :distributed_runs_active}

      set_input(ctx, b, a, "CONTROL")
      complete(ctx, await_commands(1)[b.id])
      await(fn -> Repo.reload!(root).status == :completed end)
      assert TaskRuns.check_placement_downgrade() == :ok
    end

    test "leaves new trees on root affinity without checking revisions", ctx do
      disable()
      a = task(ctx, "ticket", nil, ctx.work, on(ctx.omarchy))
      start(ctx, a)
      complete(ctx, await_commands(1)[a.id])
      await(fn -> run(a).status == :completed end)

      epic = epic(ctx)
      b = ticket(ctx, epic)
      depend(ctx, b, a)
      start(ctx, epic)
      assert owners(await_commands(1)) == %{b.id => ctx.mac.id}
    end
  end

  test "runWorkflow names the missing input when no run exists yet", ctx do
    a = task(ctx, "ticket", nil, ctx.work, on(ctx.omarchy))
    start(ctx, a)
    complete(ctx, await_commands(1)[a.id])
    await(fn -> run(a).status == :completed end)
    b = task(ctx, "ticket", nil, ctx.work, on(ctx.mac))
    depend(ctx, b, a)

    mutation = "mutation($id: Uuid4!) { runWorkflow(taskId: $id) { id } }"
    assert %{"errors" => [%{"message" => message}]} = request(ctx, mutation, %{id: b.id})
    assert message =~ "task:#{a.id} unpublished work (on location #{ctx.omarchy.location_id})"
    assert run(b) == nil
  end

  # Runs A on Omarchy to completion in an epic whose ticket B depends on it.
  defp finished_dependency(ctx, daemon, opts \\ []) do
    epic = epic(ctx)
    a = ticket(ctx, epic, ctx.omarchy)
    b = ticket(ctx, epic, daemon, opts[:workflow] || ctx.work)
    depend(ctx, b, a)

    root = start(ctx, epic)
    command = await_commands(1)[a.id]

    if opts[:disconnect] do
      accept(ctx, command)
      Peers.disconnect(ctx.omarchy)
    end

    {_, execution} = command
    Peers.report_execution(ctx.omarchy, execution, "completed", "done")
    await(fn -> Repo.reload!(a).completed_at != nil end)
    {root, a, b}
  end

  defp ticket(ctx, epic, daemon \\ nil, workflow \\ nil) do
    pin = if daemon, do: %{pinned_location_id: daemon.location_id}, else: %{}
    task(ctx, "ticket", epic, workflow || ctx.work, pin)
  end

  # As an existing client does, without naming an input.
  defp depend(ctx, task, blocker) do
    mutation = """
    mutation($task: Uuid4!, $blocker: Uuid4!) {
      createTaskDependency(taskId: $task, dependsOnId: $blocker) { id }
    }
    """

    request!(ctx, mutation, %{task: task.id, blocker: blocker.id})
  end

  defp set_input(ctx, task, blocker, input, artifact \\ nil) do
    mutation = """
    mutation($task: Uuid4!, $blocker: Uuid4!, $input: DependencyInput!, $artifact: String) {
      setTaskDependencyInput(
        taskId: $task, dependsOnId: $blocker, input: $input, artifactName: $artifact
      ) { input }
    }
    """

    request!(ctx, mutation, %{
      task: task.id,
      blocker: blocker.id,
      input: input,
      artifact: artifact
    })
  end

  defp publish(ctx, task, revisions) do
    mutation = """
    mutation($task: Uuid4!, $revisions: [String!]!) {
      setTaskPublishedRevisions(taskId: $task, revisions: $revisions) { publishedRevisions }
    }
    """

    assert %{"setTaskPublishedRevisions" => %{"publishedRevisions" => ^revisions}} =
             request!(ctx, mutation, %{task: task.id, revisions: revisions})
  end

  defp required(ctx) do
    query = "query($id: Uuid4!) { project(id: $id) { requiredRevisions } }"
    request!(ctx, query, %{id: ctx.project.id})["project"]["requiredRevisions"]
  end

  defp diagnosis(ctx, task) do
    query = """
    query($id: Uuid4!) {
      activeRun(taskId: $id) { admissionDiagnosis { code category automaticRetry unmet } }
    }
    """

    request!(ctx, query, %{id: task.id})["activeRun"]["admissionDiagnosis"]
  end

  defp decisions(ctx, task) do
    query = "query($id: Uuid4!) { placementDecisions(taskId: $id) { reason unmet } }"
    request!(ctx, query, %{id: task.id})["placementDecisions"]
  end

  defp request(ctx, query, variables), do: Peers.request(ctx.observer, query, variables)
  defp request!(ctx, query, variables), do: Peers.request!(ctx.observer, query, variables)

  defp await_diagnosis(task, unmet),
    do: await(fn -> match?(%{unmet: ^unmet}, run(task).admission_diagnosis) end)

  defp code(task), do: get_in(run(task), [Access.key(:admission_diagnosis), Access.key(:code)])

  defp owners(commands), do: Map.new(commands, fn {task, {daemon, _}} -> {task, daemon} end)

  # Daemons are never told to commit, push or move anything.
  defp assert_only_run_steps do
    refute_received %Message{topic: "daemon:" <> _}
  end
end
