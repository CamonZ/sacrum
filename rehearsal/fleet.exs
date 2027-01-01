defmodule Sacrum.Rehearsal.Fleet do
  @moduledoc """
  Accounts, daemons and running trees shared by the rehearsals. It also compiles
  against the previous release, so it uses only what both provide.
  """

  import ExUnit.Assertions
  import Sacrum.OrchestratorFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Phoenix.Socket.Message
  alias Sacrum.{Accounts, Peers, Repo}
  alias Sacrum.Orchestrator.{Scheduler, TaskRegistry}
  alias Sacrum.Repo.Schemas.TaskRun

  @deadline_ms 10_000
  @output %{
    "type" => "object",
    "properties" => %{"ticket" => %{"type" => "string"}},
    "required" => ["ticket"],
    "additionalProperties" => false
  }

  # Every process commits on its own connection, as in a release.
  def use_disposable_database! do
    database = Repo.config()[:database]

    unless String.starts_with?(database, "sacrum_rehearsal_"),
      do: raise("refusing to rehearse in #{database}, run scripts/rehearse")

    Sandbox.mode(Repo, :auto)
  end

  # Accounts, peers and trees

  def world do
    user = create_user()
    project = create_project(user)

    {epic, _} =
      linear_workflow_fixture(user, project, [
        %{"step_type" => "wait_children"},
        %{"step_type" => "finish"}
      ])

    {ticket, _} =
      linear_workflow_fixture(user, project, [
        %{
          "name" => "Work",
          "config" => %{"output_schema" => @output},
          "persistence_options" => %{"artifact" => %{"logical_name" => "result"}}
        },
        %{"step_type" => "finish"}
      ])

    start_daemons(%{
      user: user,
      project: project,
      workflows: %{"epic" => epic, "ticket" => ticket},
      observer: Peers.observer(user, project.id),
      old: enroll_unbound(user),
      a: Peers.enroll(user.id),
      b: Peers.enroll(user.id)
    })
  end

  def start_daemons(world) do
    for name <- [:old, :a, :b], reduce: world do
      world -> Map.update!(world, name, &Peers.online/1)
    end
  end

  # Clients from before locations exchange their bootstrap without one.
  def enroll_unbound(user) do
    {:ok, daemon, bootstrap} = Accounts.Daemons.create(user.id)
    {:ok, _, pair} = Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap)
    %Peers.Daemon{id: daemon.id, location_id: nil, token: pair.access_token}
  end

  def start_tree(world, owner, daemons) do
    epic = create(world, owner, nil, "epic")
    tasks = for daemon <- daemons, do: {daemon, create(world, daemon, epic.id, "ticket")}
    run = start_run(world, epic)

    tickets =
      for {daemon, task} <- tasks,
          do: %{task: task.id, peer: daemon, execution: await_command(daemon, task.id)}

    %{run: run, tickets: tickets}
  end

  def start_ticket(world, daemon, parent) do
    task = create(world, daemon, parent, "ticket")
    start_run(world, task)
    %{task: task.id, peer: daemon, execution: await_command(daemon, task.id)}
  end

  def create(world, daemon, parent, level) do
    {:ok, task} =
      Accounts.Tasks.insert(world.user.id, world.project.id, %{
        title: level,
        level: level,
        parent_id: parent,
        workspace: %{daemon_id: daemon.id}
      })

    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, world.workflows[level])
    task
  end

  def start_run(world, task) do
    %{"runWorkflow" => %{"id" => id}} =
      Peers.request!(
        world.observer,
        "mutation($id: Uuid4!) { runWorkflow(taskId: $id) { id } }",
        %{id: task.id}
      )

    Repo.get!(TaskRun, id)
  end

  def accept(ticket),
    do: Peers.report_execution(ticket.peer, ticket.execution, "in_progress")

  def complete(ticket) do
    if hd(executions_for_task(ticket.task)).status == "started", do: accept(ticket)
    output = Jason.encode!(%{ticket: ticket.task})
    Peers.report_execution(ticket.peer, ticket.execution, "completed", output)
    await(fn -> run(ticket).status == :completed end)
  end

  def run(ticket), do: Repo.get_by!(TaskRun, task_id: ticket.task)
  def owners(tree), do: Enum.map(tree.tickets, &run(&1).actual_daemon_id)

  def edit_artifact(world, ticket) do
    [artifact] =
      Accounts.Artifacts.list_for_subject(world.user.id, world.project.id, "task", ticket.task)

    {:ok, _} = Accounts.Artifacts.update(world.user.id, artifact.id, %{body: ~s({"edited":true})})
  end

  def work_executions(ticket),
    do: for(%{step_name: "Work", id: id} <- executions_for_task(ticket.task), do: id)

  # Workers

  def distribute(setting), do: Application.put_env(:sacrum, :distributed_tickets, setting)

  def stop_workers(world) do
    Peers.disconnect_all()

    for %{task_id: id} <- Accounts.TaskRuns.list_by(world.user.id),
        {pid, _} <- Registry.lookup(TaskRegistry, id) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, @deadline_ms
    end

    Enum.reduce([:old, :a, :b], world, &put_in(&2[&1].channel, nil))
  end

  # Production runs this scan every five seconds. Tests disable its timer.
  def recover do
    send(Scheduler, :recover_runs)
    :sys.get_state(Scheduler)
  end

  def await_command(%{id: daemon}, task_id) do
    topic = "daemon:" <> daemon

    assert_receive %Message{
                     topic: ^topic,
                     event: "run_step",
                     payload: %{task_id: ^task_id, id: id}
                   },
                   @deadline_ms

    id
  end

  def await(done?, deadline \\ System.monotonic_time(:millisecond) + @deadline_ms) do
    unless done?.() do
      assert System.monotonic_time(:millisecond) < deadline, "condition never held"
      recover()
      Process.sleep(10)
      await(done?, deadline)
    end
  end
end
