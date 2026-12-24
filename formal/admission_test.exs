defmodule Sacrum.AdmissionTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures
  alias Sacrum.Orchestrator.{ExecutionDispatcher, Scheduler, TaskRegistry}
  alias Sacrum.Repo.{TaskDependencies, Schemas.TaskRun}

  setup do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)
    step = create_step(user, workflow, %{})
    {:ok, workflow} = Sacrum.Accounts.Workflows.update(workflow, %{initial_step_id: step.id})
    new_task = fn -> create_task(user, project, workflow) |> assign_workspace(user.id) end
    task = new_task.()
    :ok = subscribe_to_dispatch(task)

    [a, b] =
      for _ <- 1..2 do
        blocker = new_task.()
        {:ok, _} = TaskDependencies.add_dependency(task, blocker)
        blocker
      end

    %{user: user, task: task, a: a, b: b, new_task: new_task, step: step}
  end

  test "blocker reason takes precedence over unavailable placement" do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)
    step = create_step(user, workflow, %{})
    {:ok, workflow} = Sacrum.Accounts.Workflows.update(workflow, %{initial_step_id: step.id})
    task = create_task(user, project, workflow)
    blocker = create_task(user, project, workflow)
    {:ok, _} = TaskDependencies.add_dependency(task, blocker)

    assert {:ok, %{disabled_reason_code: "blocked"}} =
             Sacrum.TaskRuns.RunControls.for_task(user.id, task)

    assert {:error, :blocked} = Scheduler.schedule_task(%{id: task.id})
    refute Repo.get_by(TaskRun, task_id: task.id)
  end

  @tag :tmp_dir
  test "public starts reject the unsafe Manual -> Dispatch prefix", ctx do
    initial = observe(ctx.task)

    retries =
      for field <- ["runWorkflow", "runWorkflow", "orchestrateTask"] do
        query = ~s(mutation { #{field}\(taskId: "#{ctx.task.id}"\) { id } })

        assert {:ok, %{errors: [%{message: "Task has incomplete blockers"}]}} =
                 Absinthe.run(query, SacrumWeb.Graphql.Schema, context: %{current_user: ctx.user})

        assert_idle(ctx.task)
        refute Repo.get_by(TaskRun, task_id: ctx.task.id)
        observe(ctx.task, "Manual")
      end

    conform(ctx, [initial | retries])
  end

  @tag :tmp_dir
  test "restart scans skip blocked roots and children while an independent run starts", ctx do
    root = create_task_run(ctx.user, ctx.task, %{status: :queued})
    child = ctx.new_task.()
    :ok = subscribe_to_dispatch(child)
    for blocker <- [ctx.a, ctx.b], do: TaskDependencies.add_dependency(child, blocker)

    child_run =
      create_task_run(ctx.user, child, %{
        status: :queued,
        parent_task_run_id: root.id,
        root_task_run_id: root.id
      })

    other = ctx.new_task.()
    subscribe_to_dispatch(other)
    create_task_run(ctx.user, other, %{status: :queued})
    initial = observe(ctx.task)
    child_initial = observe(child)
    {:ok, old} = GenServer.start_link(Scheduler, [])
    GenServer.stop(old)
    {:ok, restarted} = GenServer.start_link(Scheduler, [])
    send(restarted, :recover_runs)
    :sys.get_state(restarted)
    GenServer.stop(restarted)
    finish(other)

    for run <- [root, child_run] do
      assert Repo.reload!(run).status == :queued
      assert {:error, :blocked} = Scheduler.schedule_task_run(run.task_id, run.id)
    end

    assert_idle(ctx.task)
    assert_idle(child)

    assert {:error, :stale_dispatch} =
             ExecutionDispatcher.reserve(ctx.task, ctx.step, root, nil, [])

    conform(ctx, [initial, observe(ctx.task, "Recover")])
    conform(ctx, [child_initial, observe(child, "Recover")])
  end

  @tag :tmp_dir
  test "last completion races recovery and retry", ctx do
    create_task_run(ctx.user, ctx.task, %{status: :queued})
    initial = observe(ctx.task)
    complete(ctx.a)
    first = observe(ctx.task, "Complete")
    Scheduler.handle_info(:recover_runs, %{})
    assert_idle(ctx.task)
    scan = observe(ctx.task, "Recover")

    jobs = [
      fn -> complete(ctx.b) end,
      fn -> Scheduler.handle_info(:recover_runs, %{}) end,
      fn -> Scheduler.schedule_task(%{id: ctx.task.id}) end
    ]

    jobs |> Enum.map(&Task.async/1) |> Task.await_many()
    id = finish(ctx.task)
    assert [%{id: ^id}] = executions_for_task(ctx.task.id)
    refute_dispatch(ctx.task)
    conform(ctx, [initial, first, scan, observe(ctx.task, "Dispatch")], ["-hidden", "4"])
  end

  @tag :tmp_dir
  test "a later scan admits an eligible root after a lost notification", ctx do
    create_task_run(ctx.user, ctx.task, %{status: :queued})
    initial = observe(ctx.task)
    complete(ctx.a)
    first = observe(ctx.task, "Complete")
    Repo.update!(change(ctx.b, completed_at: DateTime.utc_now()))
    last = observe(ctx.task, "Complete")
    assert_idle(ctx.task)
    lost = observe(ctx.task, "Lose")
    Scheduler.handle_info(:recover_runs, %{})
    finish(ctx.task)

    conform(ctx, [initial, first, last, lost, %{action: "Recover"}, observe(ctx.task, "Dispatch")])
  end

  defp complete(task) do
    Repo.update!(change(task, completed_at: DateTime.utc_now()))
    :ok = Scheduler.notify_task_completed(task.id, %{})
  end

  defp finish(task) do
    [{pid, _}] = Registry.lookup(TaskRegistry, task.id)
    id = await_dispatch(task, pid)
    :ok = :gen_statem.stop(pid)
    id
  end

  defp assert_idle(task) do
    assert Registry.lookup(TaskRegistry, task.id) == []
    assert executions_for_task(task.id) == []
    refute_dispatch(task)
  end

  defp refute_dispatch(%{id: id}) do
    refute_receive %Phoenix.Socket.Broadcast{event: "run_step", payload: %{task_id: ^id}}
  end

  defp observe(task, action \\ nil) do
    kind =
      case Repo.get_by(TaskRun, task_id: task.id) do
        nil -> "none"
        %{parent_task_run_id: nil} -> "root"
        _ -> "child"
      end

    remaining = Enum.count(TaskDependencies.get_direct_blockers(task), &is_nil(&1.completed_at))
    state = %{kind: kind, remaining: remaining, executions: length(executions_for_task(task.id))}
    if action, do: %{action: action, state: state}, else: %{state: state}
  end

  defp conform(ctx, trace, opts \\ []) do
    path = Path.join(ctx.tmp_dir, "trace.json")
    File.write!(path, Jason.encode!(trace))

    {log, code} =
      System.cmd("everystate", ["conform", "-trace", path] ++ opts ++ ["formal/Admission.tla"],
        stderr_to_stdout: true
      )

    assert code == 0, log
  end
end
