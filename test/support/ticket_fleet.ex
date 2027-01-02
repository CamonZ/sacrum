defmodule Sacrum.TicketFleet do
  @moduledoc """
  Epics and tickets on a Mac and a Linux machine, driven through real
  orchestration. Commands reach the calling process as channel messages.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Sacrum.OrchestratorFixtures, except: [create_task: 3]

  alias Phoenix.Socket.Message
  alias Sacrum.{Accounts, Peers, Repo}
  alias Sacrum.Orchestrator.{Scheduler, TaskRegistry}
  alias Sacrum.Repo.Schemas.TaskRun

  @deadline_ms 10_000

  def fleet do
    user = create_user()
    on_exit(fn -> stop_orchestrators(user) end)

    in_new_project(%{
      user: user,
      mac: Peers.online(Peers.enroll(user.id)),
      omarchy: Peers.online(Peers.enroll(user.id))
    })
  end

  @doc "The same account and machines with another project and its workflows."
  def in_new_project(%{user: user} = ctx) do
    project = create_project(user)
    wait = %{"step_type" => "wait_children"}
    finish = %{"step_type" => "finish"}
    {parent, _} = linear_workflow_fixture(user, project, [wait, finish])
    {work, _} = linear_workflow_fixture(user, project, [%{"name" => "Work"}, finish])

    Map.merge(ctx, %{
      project: project,
      parent: parent,
      work: work,
      observer: Peers.observer(user, project.id)
    })
  end

  def unset, do: Application.delete_env(:sacrum, :distributed_tickets)
  def disable, do: Application.put_env(:sacrum, :distributed_tickets, false)

  def epic(ctx), do: task(ctx, "epic", nil, ctx.parent, on(ctx.mac))
  def on(daemon), do: %{workspace: %{daemon_id: daemon.id}}

  def task(ctx, level, parent, workflow, attrs \\ %{}) do
    attrs = Map.merge(attrs, %{title: level, level: level, parent_id: parent && parent.id})
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, attrs)
    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end

  def start(ctx, task, limit \\ nil) do
    mutation = """
    mutation($id: Uuid4!, $limit: Int) {
      runWorkflow(taskId: $id, maxConcurrency: $limit) { id }
    }
    """

    %{"runWorkflow" => %{"id" => id}} =
      Peers.request!(ctx.observer, mutation, %{id: task.id, limit: limit})

    Repo.get!(TaskRun, id)
  end

  def run(task), do: Repo.get_by(TaskRun, task_id: task.id)

  def accept(ctx, {daemon, execution}),
    do: Peers.report_execution(peer(ctx, daemon), execution, "in_progress")

  def complete(ctx, {daemon, execution} = command) do
    accept(ctx, command)
    Peers.report_execution(peer(ctx, daemon), execution, "completed", "done")
  end

  defp peer(ctx, daemon), do: Enum.find([ctx.mac, ctx.omarchy], &(&1.id == daemon))

  @doc "Maps each commanded task to its daemon and execution."
  def await_commands(count, commands \\ %{}, deadline \\ deadline())
  def await_commands(0, commands, _deadline), do: commands

  def await_commands(count, commands, deadline) do
    receive do
      %Message{topic: "daemon:" <> daemon, event: "run_step", payload: payload} ->
        commands = Map.put(commands, payload.task_id, {daemon, payload.id})
        await_commands(count - 1, commands, deadline)
    after
      20 ->
        assert now() < deadline, "#{count} commands never arrived"
        recover()
        await_commands(count, commands, deadline)
    end
  end

  def await(done?, deadline \\ deadline()) do
    unless done?.() do
      assert now() < deadline, "condition never held"
      recover()
      Process.sleep(10)
      await(done?, deadline)
    end
  end

  @doc "Runs the scan that production repeats every five seconds. Tests disable its timer."
  def recover do
    send(Scheduler, :recover_runs)
    :sys.get_state(Scheduler)
  end

  def stop_orchestrators(user) do
    for %{task_id: id} <- Accounts.TaskRuns.list_by(user.id),
        {pid, _} <- Registry.lookup(TaskRegistry, id),
        do: kill_idle(pid)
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

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, @deadline_ms
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp deadline, do: now() + @deadline_ms
end
