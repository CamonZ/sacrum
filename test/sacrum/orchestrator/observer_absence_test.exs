defmodule Sacrum.Orchestrator.ObserverAbsenceTest do
  @moduledoc """
  Six sibling tickets on two daemons while the observing client comes and goes.
  Writes commit, so the observer receives real WAL projections.
  See "Observer absence verification" in docs/testing.md.
  """

  use ExUnit.Case, async: false
  use ExUnitProperties

  import Sacrum.CdcAssertions, only: [start_consumer!: 0]
  import Sacrum.OrchestratorFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Phoenix.Socket.Message
  alias Sacrum.{Accounts, Peers, Repo}
  alias Sacrum.Orchestrator.{ExecutionPool, Scheduler, TaskRegistry}

  @homes %{1 => :a, 2 => :a, 5 => :a, 3 => :b, 4 => :b, 6 => :b}
  @limits %{a: 2, b: 1}
  @deadline_ms 10_000

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    Application.put_env(:sacrum, :distributed_tickets, true)

    # One shared connection without a sandbox transaction, so every write commits.
    owner = Sandbox.start_owner!(Repo, shared: true, sandbox: false)

    on_exit(fn ->
      Sandbox.stop_owner(owner)
      Application.put_env(:sacrum, :distributed_tickets, previous)
    end)

    start_consumer!()
    :ok
  end

  test "six tickets finish once on their owners while the observer is away" do
    with_world(fn world ->
      world = world |> start_epic() |> settle()
      assert running(world) == %{a: 2, b: 1}

      world = leave(world)
      before = Map.keys(world.executions)

      world = Enum.reduce(1..5, world, fn _, world -> world |> complete_any() |> settle() end)
      refute world.observer.channel
      assert map_size(world.executions) == 6
      assert length(before) == 3

      # The last ticket's owner process dies while its daemon keeps working.
      [last] = in_flight(world)
      kill_owner(world, last)
      world = world |> recover_owner(last) |> complete(last) |> finish_epic()

      world = rejoin(world)
      assert world.shown == expected(world)
      assert_reconciled(world)
    end)
  end

  property "generated absences, reconnects and completions agree with a slot model" do
    check all(commands <- list_of(command(), max_length: 14), max_runs: 12) do
      with_world(fn world ->
        world = world |> start_epic() |> settle()
        world = Enum.reduce(commands, world, &(&2 |> apply_command(&1) |> settle()))

        world = drain(world)
        world = if world.observer.channel, do: world, else: rejoin(world)
        world |> await_shown() |> assert_reconciled()
      end)
    end
  end

  test "offline pins and incompatible requests wait without borrowing another location" do
    with_world(fn world ->
      offline = Peers.enroll(world.user.id)
      allow(world, offline)
      offline = offline |> Peers.online() |> Peers.disconnect()

      rejected = [
        {%{pinnedLocationId: offline.location_id},
         "No connected daemon is available for task execution",
         [{offline.id, "daemon_unavailable", []}]},
        {%{placementRequirements: ["tool:xcode"], pinnedLocationId: world.a.location_id},
         "Check the location OS, tools, harnesses and inference providers against the task requirements",
         [{world.a.id, "missing_capability", ["tool:xcode"]}]}
      ]

      for {attrs, message, decisions} <- rejected do
        id = create_ticket(world, "Alone", attrs)
        assert %{"errors" => [%{"message" => ^message}]} = run_workflow(world, id)
        assert decisions(world, id) == decisions
        assert runs(world, id) == []
      end

      # The same requests beside a runnable sibling stay queued and unowned.
      epic = create_epic(world)

      pinned =
        create_ticket(world, "Pinned", %{parentId: epic, pinnedLocationId: offline.location_id})

      xcode =
        create_ticket(world, "Xcode", %{parentId: epic, placementRequirements: ["tool:xcode"]})

      plain =
        create_ticket(world, "Plain", %{parentId: epic, pinnedLocationId: world.b.location_id})

      assert %{"data" => %{"runWorkflow" => %{"id" => root}}} = run_workflow(world, epic)
      execution = await_command(world.b, plain)
      Peers.report_execution(world.b, execution, "completed", "plain")
      await(fn -> match?([%{"status" => "completed"}], runs(world, plain)) end)
      recover()

      for id <- [pinned, xcode] do
        assert [%{"status" => "queued", "actualDaemonId" => nil}] = runs(world, id)
        assert executions_for_task(id) == []
      end

      refute_received %Message{event: "run_step"}

      offline = Peers.online(offline)
      execution = await_command(offline, pinned)
      assert [%{"actualDaemonId" => id}] = runs(world, pinned)
      assert id == offline.id
      Peers.report_execution(offline, execution, "completed", "pinned")
      await(fn -> match?([%{"status" => "completed"}], runs(world, pinned)) end)

      recover()
      assert executions_for_task(xcode) == []
      refute_received %Message{event: "run_step"}
      [%{"id" => queued}] = runs(world, xcode)
      for run <- [queued, root], do: assert({:ok, :stopped} = Sacrum.Orchestrator.stop_run(run))
    end)
  end

  # Commands and the model

  defp command do
    frequency([
      {4, tuple({constant(:complete), integer(0..5)})},
      {2, tuple({constant(:accept), integer(0..5)})},
      {2, constant(:toggle_observer)},
      {2, tuple({constant(:reconnect), member_of([:a, :b])})},
      {1, constant(:recover)}
    ])
  end

  defp apply_command(world, {kind, pick}) when kind in [:complete, :accept] do
    case in_flight(world) do
      [] -> world
      tickets -> apply(__MODULE__, kind, [world, Enum.at(tickets, rem(pick, length(tickets)))])
    end
  end

  defp apply_command(%{observer: %{channel: nil}} = world, :toggle_observer), do: rejoin(world)
  defp apply_command(world, :toggle_observer), do: leave(world)

  defp apply_command(world, {:reconnect, location}) do
    unaccepted =
      for {ticket, %{state: :sent}} <- world.executions, @homes[ticket] == location, do: ticket

    peer = world |> Map.fetch!(location) |> Peers.disconnect() |> Peers.online()
    world = Map.put(world, location, peer)

    # Only commands the daemon never accepted are sent again, each once.
    {world, replayed} = receive_replays(world, peer, [])
    assert Enum.sort(replayed) == Enum.sort(unaccepted)
    world
  end

  defp apply_command(world, :recover) do
    recover()
    world
  end

  # Each location runs the smaller of its limit and its unfinished tickets.
  defp predicted(world) do
    Map.new(@limits, fn {location, limit} ->
      unfinished =
        Enum.count(@homes, fn {ticket, home} ->
          home == location and world.executions[ticket][:state] != :done
        end)

      {location, min(limit, unfinished)}
    end)
  end

  defp running(world) do
    tickets = in_flight(world)

    Map.new(@limits, fn {location, _} ->
      {location, Enum.count(tickets, &(@homes[&1] == location))}
    end)
  end

  defp in_flight(world),
    do: for({ticket, %{state: state}} <- Enum.sort(world.executions), state != :done, do: ticket)

  # Queued tickets are left out because placement can requeue them at any time.
  defp expected(world) do
    Map.new(world.executions, fn {ticket, %{state: state}} ->
      {ticket, if(state == :done, do: "completed", else: "executing")}
    end)
  end

  # Driving the peers

  def accept(world, ticket) do
    Peers.report_execution(home(world, ticket), world.executions[ticket].id, "in_progress")
    put_in(world.executions[ticket].state, :accepted)
  end

  def complete(world, ticket) do
    world = accept(world, ticket)
    id = world.executions[ticket].id
    Peers.report_execution(home(world, ticket), id, "completed", output(ticket))
    put_in(world.executions[ticket].state, :done)
  end

  defp complete_any(world), do: complete(world, world |> in_flight() |> hd())

  defp drain(world) do
    case in_flight(world) do
      [] -> finish_epic(world)
      [ticket | _] -> world |> complete(ticket) |> settle() |> drain()
    end
  end

  # Consumes pushes until the fleet matches the model, then checks that the
  # pool agrees and a joined observer was shown every change.
  defp settle(world) do
    world = pump(world, &(running(&1) == predicted(&1)))
    in_use = ExecutionPool.pool_status().in_use_by_daemon

    for {location, limit} <- @limits,
        do: assert(Map.get(in_use, Map.fetch!(world, location).id, 0) <= limit)

    if world.observer.channel, do: await_shown(world), else: world
  end

  defp await_shown(world),
    do: pump(world, &(Map.take(&1.shown, Map.keys(&1.executions)) == expected(&1)))

  defp finish_epic(world) do
    await(fn -> match?([%{"status" => "completed"}], runs(world, world.epic)) end)
    world
  end

  defp pump(world, done?, deadline \\ deadline()) do
    cond do
      done?.(world) ->
        world

      now() > deadline ->
        flunk("fleet never settled: #{inspect(Map.take(world, [:executions, :shown]))}")

      true ->
        receive do
          %Message{} = message -> world |> receive_push(message) |> pump(done?, deadline)
        after
          20 ->
            recover()
            pump(world, done?, deadline)
        end
    end
  end

  defp receive_push(world, %Message{topic: "daemon:" <> daemon, event: "run_step"} = message) do
    %{id: id, task_id: task_id} = message.payload
    ticket = Map.fetch!(world.tickets, task_id)
    assert daemon == home(world, ticket).id, "ticket #{ticket} reached another daemon"
    refute world.executions[ticket], "ticket #{ticket} was dispatched twice"

    world = put_in(world.executions[ticket], %{id: id, state: :sent})
    location = @homes[ticket]
    assert running(world)[location] <= @limits[location]
    world
  end

  defp receive_push(world, %Message{topic: "project:" <> _, event: "task_run_" <> kind} = message)
       when kind in ["created", "updated"] do
    assert world.observer.channel, "an absent observer received #{message.event}"
    show(world, message.payload.task_id, message.payload.status, message.payload.updated_at)
  end

  defp receive_push(world, %Message{topic: "project:" <> _}) do
    assert world.observer.channel, "an absent observer received a push"
    world
  end

  defp receive_push(world, _message), do: world

  defp receive_replays(world, %{id: daemon} = peer, replayed) do
    topic = "daemon:" <> daemon

    receive do
      %Message{topic: ^topic, event: "run_step", payload: %{id: id, task_id: task_id}} ->
        ticket = Map.fetch!(world.tickets, task_id)
        assert world.executions[ticket].id == id
        receive_replays(world, peer, [ticket | replayed])
    after
      0 -> {world, replayed}
    end
  end

  # An event committed before the snapshot can arrive after it.
  defp show(world, task_id, status, updated_at) do
    ticket = world.tickets[task_id]

    if ticket && DateTime.compare(updated_at, world.seen[ticket] || updated_at) != :lt do
      world
      |> put_in([:shown, ticket], status)
      |> put_in([:seen, ticket], updated_at)
    else
      world
    end
  end

  defp leave(world) do
    observer = Peers.disconnect(world.observer)
    # Pushes already in flight belong to the time before the disconnect.
    flush_project(observer.topic)
    %{world | observer: observer}
  end

  defp flush_project(topic) do
    receive do
      %Message{topic: ^topic} -> flush_project(topic)
    after
      0 -> :ok
    end
  end

  defp rejoin(world) do
    refute_received %Message{topic: "project:" <> _}
    world = %{world | observer: Peers.watch(world.observer)}

    Enum.reduce(history(world), world, fn run, world ->
      {:ok, updated_at, _} = DateTime.from_iso8601(run["updatedAt"])
      show(world, run["taskId"], run["status"], updated_at)
    end)
  end

  # Six results as the observer reads them, against what each daemon reported.
  defp assert_reconciled(world) do
    results =
      for run <- history(world), ticket = world.tickets[run["taskId"]], into: %{} do
        assert [%{"id" => id, "status" => "completed"}] = executions(world, run["id"])

        assert [%{"latestStepExecution" => %{"id" => ^id, "output" => output}}] =
                 runs(world, run["taskId"])

        {ticket, {run["actualLocationId"], run["status"], id, output}}
      end

    assert results ==
             Map.new(@homes, fn {ticket, _} ->
               {ticket,
                {home(world, ticket).location_id, "completed", world.executions[ticket].id,
                 output(ticket)}}
             end)

    # One run per ticket plus the epic's own.
    assert length(history(world)) == 7
    refute_received %Message{event: "run_step"}
  end

  defp kill_owner(world, ticket) do
    [{pid, _}] = Registry.lookup(TaskRegistry, task_id(world, ticket))
    assert kill_idle(pid) == :killed
  end

  # Dying during a query would take the shared connection along. A suspended
  # process is between events and runs none.
  defp kill_idle(pid) do
    ref = Process.monitor(pid)

    try do
      :sys.suspend(pid)
      Process.exit(pid, :kill)
    catch
      :exit, _ -> :already_stopped
    end

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, @deadline_ms
    reason
  end

  # The command was never accepted, so recovery repeats it with the same ID. A
  # scan can precede the release of the dead owner's slot, which the next retries.
  defp recover_owner(world, ticket) do
    assert await_command(home(world, ticket), task_id(world, ticket)) ==
             world.executions[ticket].id

    world
  end

  # Production runs this scan every five seconds. Tests disable its timer.
  defp recover do
    send(Scheduler, :recover_runs)
    :sys.get_state(Scheduler)
  end

  defp await(done?, deadline \\ deadline()) do
    unless done?.() do
      assert now() < deadline, "condition never held"
      recover()
      Process.sleep(10)
      await(done?, deadline)
    end
  end

  defp await_command(peer, task_id, deadline \\ deadline()) do
    topic = "daemon:" <> peer.id
    recover()

    receive do
      %Message{topic: ^topic, event: "run_step", payload: %{task_id: ^task_id, id: id}} -> id
    after
      20 ->
        assert now() < deadline, "no command arrived"
        await_command(peer, task_id, deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp deadline, do: now() + @deadline_ms
  defp home(world, ticket), do: Map.fetch!(world, @homes[ticket])
  defp output(ticket), do: "result of ticket #{ticket}"

  defp task_id(world, ticket),
    do: Enum.find_value(world.tickets, fn {id, number} -> number == ticket && id end)

  # The account, its workflow and its peers

  # A failing generated case is retried smaller, so each one cleans up after itself.
  defp with_world(fun) do
    user = create_user()

    try do
      user |> world() |> fun.()
    after
      stop_all(user)
      Peers.disconnect_all()
      flush()
    end
  end

  defp world(user) do
    project = create_project(user)

    {:ok, project} =
      Accounts.Projects.update(project, %{require_locations: true, require_capabilities: true})

    {epic_workflow, _} =
      linear_workflow_fixture(user, project, [
        %{"step_type" => "wait_children"},
        %{"step_type" => "finish"}
      ])

    {ticket_workflow, _} =
      linear_workflow_fixture(user, project, [%{"name" => "Work"}, %{"step_type" => "finish"}])

    world = %{
      user: user,
      project: project,
      epic_workflow: epic_workflow.id,
      ticket_workflow: ticket_workflow.id,
      observer: Peers.observer(user, project.id),
      a: Peers.enroll(user.id, @limits.a),
      b: Peers.enroll(user.id, @limits.b),
      tickets: %{},
      executions: %{},
      shown: %{},
      seen: %{}
    }

    for location <- [:a, :b], reduce: %{world | observer: Peers.watch(world.observer)} do
      world ->
        allow(world, world[location])
        Map.update!(world, location, &Peers.online/1)
    end
  end

  defp allow(world, peer) do
    Peers.request!(
      world.observer,
      """
      mutation($project: Uuid4!, $location: Uuid4!) {
        setProjectLocation(projectId: $project, locationId: $location, enabled: true) { enabled }
      }
      """,
      %{project: world.project.id, location: peer.location_id}
    )
  end

  defp start_epic(world) do
    epic = create_epic(world)

    tickets =
      Map.new(1..6, fn ticket ->
        attrs = %{parentId: epic, pinnedLocationId: home(world, ticket).location_id}
        {create_ticket(world, "Ticket #{ticket}", attrs), ticket}
      end)

    assert %{"data" => %{"runWorkflow" => %{}}} = run_workflow(world, epic)
    Map.merge(world, %{epic: epic, tickets: tickets})
  end

  defp create_epic(world),
    do: create(world, %{title: "Epic", level: "epic", workflowId: world.epic_workflow})

  defp create_ticket(world, title, attrs) do
    create(
      world,
      Map.merge(%{title: title, level: "ticket", workflowId: world.ticket_workflow}, attrs)
    )
  end

  defp create(world, attrs) do
    Peers.request!(
      world.observer,
      """
      mutation($projectId: Uuid4!, $title: String!, $level: String, $workflowId: Uuid4,
               $parentId: Uuid4, $pinnedLocationId: Uuid4, $placementRequirements: [String!]) {
        createTask(projectId: $projectId, title: $title, level: $level, workflowId: $workflowId,
                   parentId: $parentId, pinnedLocationId: $pinnedLocationId,
                   placementRequirements: $placementRequirements) { id }
      }
      """,
      Map.put(attrs, :projectId, world.project.id)
    )["createTask"]["id"]
  end

  defp run_workflow(world, id),
    do:
      Peers.request(
        world.observer,
        "mutation($id: Uuid4!) { runWorkflow(taskId: $id) { id } }",
        %{id: id}
      )

  defp history(world) do
    Peers.request!(
      world.observer,
      """
      query($id: Uuid4!) {
        projectRunHistory(projectId: $id, includeCompleted: true, limit: 50) {
          entries { taskRun { id taskId status updatedAt actualLocationId } }
        }
      }
      """,
      %{id: world.project.id}
    )["projectRunHistory"]["entries"]
    |> Enum.map(& &1["taskRun"])
  end

  defp runs(world, task_id) do
    Peers.request!(
      world.observer,
      """
      query($id: Uuid4!) {
        taskRuns(taskId: $id) { id status actualDaemonId latestStepExecution { id output } }
      }
      """,
      %{id: task_id}
    )["taskRuns"]
  end

  defp executions(world, run_id) do
    Peers.request!(
      world.observer,
      "query($id: Uuid4!) { taskRunExecutions(taskRunId: $id) { entries { id status } } }",
      %{id: run_id}
    )["taskRunExecutions"]["entries"]
  end

  defp decisions(world, task_id) do
    query = "query($id: Uuid4!) { placementDecisions(taskId: $id) { daemonId reason unmet } }"

    for row <- Peers.request!(world.observer, query, %{id: task_id})["placementDecisions"],
        do: {row["daemonId"], row["reason"], row["unmet"]}
  end

  defp stop_all(user) do
    for %{task_id: id} <- Accounts.TaskRuns.list_by(user.id),
        {pid, _} <- Registry.lookup(TaskRegistry, id),
        do: kill_idle(pid)

    Repo.delete!(user)
  end

  defp flush do
    receive do
      %Message{} -> flush()
    after
      0 -> :ok
    end
  end
end
