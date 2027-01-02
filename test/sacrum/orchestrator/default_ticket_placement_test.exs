defmodule Sacrum.Orchestrator.DefaultTicketPlacementTest do
  @moduledoc """
  The placement policy new trees get from the deployment setting, through real
  orchestration with a Mac epic and tickets on two locations.
  """

  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures, except: [create_task: 3]

  alias Phoenix.Socket.Message
  alias Sacrum.{Accounts, Peers}
  alias Sacrum.Orchestrator.{ExecutionPool, Scheduler, TaskRegistry}
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.Repo.TaskRuns

  @variable "SACRUM_DISTRIBUTED_TICKETS"
  @deadline_ms 10_000

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)
  end

  describe "the deployment setting" do
    setup do
      previous = System.get_env(@variable)

      on_exit(fn ->
        if previous,
          do: System.put_env(@variable, previous),
          else: System.delete_env(@variable)
      end)
    end

    test "is on when unset and off for every value except true" do
      for {value, expected} <- [
            {nil, true},
            {"true", true},
            {"false", false},
            {"", false},
            {"0", false},
            {"FALSE", false}
          ] do
        System.put_env(%{@variable => value})
        config = Config.Reader.read!("config/runtime.exs", env: :test)
        assert config[:sacrum][:distributed_tickets] == expected, inspect(value)
      end
    end
  end

  describe "a Mac epic" do
    setup do
      user = create_user()
      project = create_project(user)
      wait = %{"step_type" => "wait_children"}
      finish = %{"step_type" => "finish"}
      {parent, _} = linear_workflow_fixture(user, project, [wait, finish])
      {work, _} = linear_workflow_fixture(user, project, [%{"name" => "Work"}, finish])

      ctx = %{
        user: user,
        project: project,
        parent: parent,
        work: work,
        observer: Peers.observer(user, project.id),
        mac: Peers.online(Peers.enroll(user.id)),
        omarchy: Peers.online(Peers.enroll(user.id))
      }

      on_exit(fn -> stop_orchestrators(user) end)
      ctx
    end

    test "starts a pinned ticket on Omarchy beside its siblings under one limit", ctx do
      unset()
      epic = epic(ctx)

      pinned =
        task(ctx, "ticket", epic, ctx.parent, %{pinned_location_id: ctx.omarchy.location_id})

      nested = task(ctx, "task", pinned, ctx.work)
      siblings = for _ <- 1..2, do: task(ctx, "ticket", epic, ctx.work, on(ctx.mac))

      root = start(ctx, epic, 2)
      assert root.distributed_tickets

      first = await_commands(2)
      recover()
      refute_received %Message{event: "run_step"}
      assert ExecutionPool.pool_status().in_use_by_scope[root.id] == 2

      # A finished command frees the tree's slot for whichever task still waits.
      [{done, _} | _] = Enum.to_list(first)
      complete(ctx, first[done])
      commands = Map.merge(first, await_commands(1))

      assert Map.new(commands, fn {task, {daemon, _}} -> {task, daemon} end) ==
               Map.new([{nested.id, ctx.omarchy.id} | Enum.map(siblings, &{&1.id, ctx.mac.id})])

      assert run(epic).actual_daemon_id == ctx.mac.id
      assert run(pinned).actual_daemon_id == ctx.omarchy.id
      assert run(nested).actual_daemon_id == ctx.omarchy.id

      for {task, command} <- commands, task != done, do: complete(ctx, command)
      await(fn -> Repo.reload!(root).status == :completed end)
      for {task, {_, id}} <- commands, do: assert([%{id: ^id}] = executions_for_task(task))
    end

    test "an unaccepted command returns to its owner after a restart with the setting off", ctx do
      unset()
      epic = epic(ctx)

      ticket =
        task(ctx, "ticket", epic, ctx.work, %{pinned_location_id: ctx.omarchy.location_id})

      root = start(ctx, epic)
      assert %{} = sent = await_commands(1)

      disable()
      omarchy = Peers.disconnect(ctx.omarchy)
      stop_orchestrators(ctx.user)
      omarchy = Peers.online(omarchy)
      assert await_commands(1) == sent

      assert run(ticket).actual_daemon_id == omarchy.id
      assert Repo.reload!(root).distributed_tickets
      assert TaskRuns.check_placement_downgrade() == {:error, :distributed_runs_active}

      complete(%{ctx | omarchy: omarchy}, sent[ticket.id])
      await(fn -> Repo.reload!(root).status == :completed end)
      assert TaskRuns.check_placement_downgrade() == :ok
    end

    test "created with the setting off keeps its tickets there after an upgrade", ctx do
      disable()
      old = epic(ctx)
      pin = %{pinned_location_id: ctx.omarchy.location_id}
      pinned = task(ctx, "ticket", old, ctx.work, pin)
      follower = task(ctx, "ticket", old, ctx.work)
      root = start(ctx, old)
      refute root.distributed_tickets

      assert await_commands(1) |> Map.keys() == [follower.id]
      unset()
      stop_orchestrators(ctx.user)
      recover()
      await(fn -> run(pinned).admission_diagnosis != nil end)

      assert run(pinned).admission_diagnosis.code == "pinned_location_conflict"
      assert executions_for_task(pinned.id) == []
      assert run(follower).actual_daemon_id == ctx.mac.id
      refute Repo.reload!(root).distributed_tickets

      # Only a tree created after the upgrade gets the new policy.
      new = epic(ctx)
      ticket = task(ctx, "ticket", new, ctx.work, pin)
      assert start(ctx, new).distributed_tickets
      await(fn -> run(ticket) && run(ticket).actual_daemon_id == ctx.omarchy.id end)
      assert TaskRuns.check_placement_downgrade() == {:error, :distributed_admissions_enabled}
    end
  end

  defp unset, do: Application.delete_env(:sacrum, :distributed_tickets)
  defp disable, do: Application.put_env(:sacrum, :distributed_tickets, false)

  defp epic(ctx), do: task(ctx, "epic", nil, ctx.parent, on(ctx.mac))
  defp on(daemon), do: %{workspace: %{daemon_id: daemon.id}}

  defp task(ctx, level, parent, workflow, attrs \\ %{}) do
    attrs = Map.merge(attrs, %{title: level, level: level, parent_id: parent && parent.id})
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, attrs)
    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end

  defp start(ctx, task, limit \\ nil) do
    mutation = """
    mutation($id: Uuid4!, $limit: Int) {
      runWorkflow(taskId: $id, maxConcurrency: $limit) { id }
    }
    """

    %{"runWorkflow" => %{"id" => id}} =
      Peers.request!(ctx.observer, mutation, %{id: task.id, limit: limit})

    Repo.get!(TaskRun, id)
  end

  defp run(task), do: Repo.get_by(TaskRun, task_id: task.id)

  defp complete(ctx, {daemon, execution}) do
    peer = Enum.find([ctx.mac, ctx.omarchy], &(&1.id == daemon))
    Peers.report_execution(peer, execution, "in_progress")
    Peers.report_execution(peer, execution, "completed", "done")
  end

  # Maps each commanded task to its daemon and execution.
  defp await_commands(count, commands \\ %{}, deadline \\ deadline())
  defp await_commands(0, commands, _deadline), do: commands

  defp await_commands(count, commands, deadline) do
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

  defp await(done?, deadline \\ deadline()) do
    unless done?.() do
      assert now() < deadline, "condition never held"
      recover()
      Process.sleep(10)
      await(done?, deadline)
    end
  end

  # Production runs this scan every five seconds. Tests disable its timer.
  defp recover do
    send(Scheduler, :recover_runs)
    :sys.get_state(Scheduler)
  end

  defp stop_orchestrators(user) do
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
