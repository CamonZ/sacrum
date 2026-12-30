defmodule Sacrum.Orchestrator.DistributedTicketsTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures
  alias Sacrum.Accounts
  alias Sacrum.Orchestrator
  alias Sacrum.Orchestrator.{ExecutionPool, TaskOrchestrator, TaskRunPlacement}
  alias Sacrum.Repo.Schemas.StepExecution

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> enable(previous) end)
    enable(false)
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)
    create_step(user, workflow, %{name: "Work", harness: "codex"})
    %{user: user, project: project, workflow: workflow, a: daemon(user), b: daemon(user)}
  end

  test "six ticket owners survive restart and consume separate slots under one limit", ctx do
    legacy = root(ctx)
    enable(true)
    root = root(ctx)
    assert {:error, :distributed_admissions_enabled} = Repo.TaskRuns.check_placement_downgrade()

    tickets =
      for n <- 1..6 do
        owner = if n in [1, 2, 5], do: ctx.a, else: ctx.b
        {task, run} = child(ctx, root, "ticket", owner)
        dispatch(ctx, task, run, owner)
      end

    pool = ExecutionPool.pool_status()
    assert pool.in_use_by_daemon[ctx.a] == 3
    assert pool.in_use_by_daemon[ctx.b] == 3
    assert pool.in_use_by_scope[root.id] == 6

    {_, remote, _, _} = Enum.at(tickets, 2)
    assert_local_children(ctx, remote)
    assert_conflict(ctx, legacy, "ticket", ctx.b, ctx.a)
    enable(false)
    assert {:ok, :stopped} = Orchestrator.stop_run(root.id)
    assert {:error, :distributed_runs_active} = Repo.TaskRuns.check_placement_downgrade()

    for {task, run, topic, id} <- tickets do
      stop_supervised!({TaskOrchestrator, task.id})
      pid = start_orchestrator!(task, ctx.user, task_run_id: run.id)
      assert_recovered(pid, id, 1000)
      assert [%{id: ^id}] = executions_for_task(task.id)
      stop_supervised!({TaskOrchestrator, task.id})
      assert {:ok, :stopped} = Orchestrator.stop_run(run.id)

      assert_receive %Phoenix.Socket.Broadcast{
        topic: ^topic,
        event: "cancel_step",
        payload: %{step_execution_id: ^id}
      }
    end

    refute_received %Phoenix.Socket.Broadcast{event: "run_step"}
    assert :ok = Repo.TaskRuns.check_placement_downgrade()
    refute root(ctx).distributed_tickets
  end

  test "legacy attempts keep root affinity across activation and deactivation", ctx do
    legacy = root(ctx)
    {task, run} = child(ctx, legacy, "ticket", nil)
    {_, _, topic, id} = dispatch(ctx, task, run, ctx.a)
    enable(true)
    distributed = root(ctx)
    :ok = Sacrum.TestWorkspace.connect_daemon(ctx.b, ctx.user.id)
    {ticket, child_run} = child(ctx, distributed, "ticket", nil)
    assert {:ok, _, opts} = TaskRunPlacement.resolve_admission_options(ticket, child_run)
    assert opts[:daemon_id] == ctx.b

    for enabled <- [true, false] do
      enable(enabled)
      stop_supervised!({TaskOrchestrator, task.id})
      pid = start_orchestrator!(task, ctx.user, task_run_id: run.id)
      assert_recovered(pid, id, 1000)
      assert Repo.reload!(run).actual_daemon_id == ctx.a

      assert {:ok, _, opts} =
               TaskRunPlacement.resolve_admission_options(ticket, Repo.reload!(child_run))

      assert opts[:daemon_id] == ctx.b
    end

    stop_supervised!({TaskOrchestrator, task.id})
    assert {:ok, :stopped} = Orchestrator.stop_run(run.id)

    assert_receive %Phoenix.Socket.Broadcast{
      topic: ^topic,
      event: "cancel_step",
      payload: %{step_execution_id: ^id}
    }

    refute_received %Phoenix.Socket.Broadcast{event: "run_step"}
  end

  defp dispatch(ctx, task, run, owner) do
    pid = start_orchestrator!(task, ctx.user, task_run_id: run.id)
    topic = "daemon:" <> owner

    assert_receive %Phoenix.Socket.Broadcast{
                     topic: ^topic,
                     event: "run_step",
                     payload: %{id: id}
                   },
                   3000

    assert {:executing, %{current_execution_id: ^id}} = :sys.get_state(pid)
    assert Repo.reload!(run).actual_daemon_id == owner

    assert Enum.any?(
             Repo.StepExecutions.pending_run_steps(ctx.user.id, owner),
             &(&1.execution.id == id)
           )

    {:ok, _} =
      Accounts.StepExecutions.update(Repo.get!(StepExecution, id), %{status: "in_progress"})

    {task, run, topic, id}
  end

  defp assert_recovered(_, _, 0), do: flunk("did not recover execution")

  defp assert_recovered(pid, id, tries) do
    case :sys.get_state(pid) do
      {:executing, %{current_execution_id: ^id}} -> :ok
      _ -> assert_recovered(pid, id, tries - 1)
    end
  end

  defp assert_local_children(ctx, remote) do
    {task, run} = child(ctx, remote, "task", nil)
    assert {:ok, placed, opts} = TaskRunPlacement.resolve_admission_options(task, run)
    assert placed.workspace.daemon_id == ctx.b
    assert opts[:daemon_id] == ctx.b
    assert_conflict(ctx, remote, "task", ctx.a, ctx.b)
    assert {:ok, :stopped} = Orchestrator.stop_run(run.id)
  end

  defp assert_conflict(ctx, parent, level, assigned, expected) do
    {task, run} = child(ctx, parent, level, assigned)

    assert {:error, {:child_daemon_conflict, ^assigned, ^expected}} =
             TaskRunPlacement.resolve_admission_options(task, run)

    assert is_nil(Repo.reload!(run).actual_daemon_id)
    assert {:ok, :stopped} = Orchestrator.stop_run(run.id)
  end

  defp enable(flag), do: Application.put_env(:sacrum, :distributed_tickets, flag)

  defp daemon(user) do
    {:ok, daemon, secret} = Repo.Daemons.create(user.id)
    {:ok, _, _} = Accounts.Daemons.exchange_bootstrap(daemon.id, secret)
    SacrumWeb.Endpoint.subscribe("daemon:" <> daemon.id)
    daemon.id
  end

  defp root(ctx) do
    epic = task(ctx, nil, "epic", ctx.a)
    create_task_run(ctx.user, epic, %{max_concurrency: 6})
  end

  defp child(ctx, parent, level, owner) do
    task = task(ctx, parent.task_id, level, owner)

    run =
      create_task_run(ctx.user, task, %{
        status: :queued,
        parent_task_run_id: parent.id,
        root_task_run_id: parent.root_task_run_id || parent.id
      })

    {task, run}
  end

  defp task(ctx, parent, level, owner) do
    {:ok, task} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
        title: level,
        parent_id: parent,
        level: level,
        workspace: %{daemon_id: owner}
      })

    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, ctx.workflow)
    task
  end
end
