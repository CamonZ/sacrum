defmodule Sacrum.Orchestrator.SchedulerTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures,
    only: [
      subscribe_to_dispatch: 1,
      await_dispatch: 2,
      await_exit: 1,
      create_user: 0,
      create_project: 1,
      create_workflow: 2,
      create_step: 3
    ]

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{ExecutionPool, Scheduler}
  alias Sacrum.Orchestrator.TaskRegistry
  alias Sacrum.Repo

  defp create_task(user, project, attrs \\ %{}) do
    default_attrs = %{
      title: "Test Task",
      description: "Test description",
      level: "task",
      priority: "medium",
      tags: ["test"]
    }

    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, Map.merge(default_attrs, attrs))
    task = assign_workspace(task, user.id)
    :ok = subscribe_to_dispatch(task)
    task
  end

  defp assign_workflow_to_task(_user, task, workflow) do
    {:ok, updated_task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    updated_task
  end

  defp add_dependency(task, depends_on) do
    {:ok, _} = Repo.TaskDependencies.add_dependency(task, depends_on)
  end

  defp mark_task_completed(task) do
    changeset = Ecto.Changeset.change(task, %{completed_at: DateTime.utc_now()})
    {:ok, updated_task} = Repo.update(changeset)
    updated_task
  end

  describe "schedule_task/1" do
    test "schedules a valid task with workflow" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Step 1", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      task = create_task(user, project)
      task = assign_workflow_to_task(user, task, workflow)

      # Schedule the task
      result = Scheduler.schedule_task(%{id: task.id})

      # Verify orchestrator was started
      assert result == :ok
      finish_dispatch(task)
    end

    test "creates a queued TaskRun before execution slot is granted" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Step 1", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      task = create_task(user, project)
      task = assign_workflow_to_task(user, task, workflow)

      daemon_id = Sacrum.Repo.Schemas.Task.workspace_daemon(task)
      daemon = Repo.get!(Sacrum.Repo.Schemas.Daemon, daemon_id)
      {:ok, _daemon} = Repo.Daemons.update_max_concurrency(daemon, 1)
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), Process.whereis(ExecutionPool))

      {:ok, held_slot} =
        ExecutionPool.request_slot(self(), 1_000,
          daemon_id: daemon_id,
          daemon_max_concurrency: 1,
          attempt_id: Ecto.UUID.generate()
        )

      assert :ok = Scheduler.schedule_task(%{id: task.id})

      {:ok, task_run} = Accounts.TaskRuns.get_active_for_task(user.id, task.id)
      assert task_run.status == :queued
      assert task_run.latest_step_execution_id == nil
      :ok = ExecutionPool.release_slot(held_slot)
      finish_dispatch(task)
    end

    test "persists max concurrency on a newly scheduled root TaskRun" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Step 1", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      task = create_task(user, project)
      task = assign_workflow_to_task(user, task, workflow)

      assert :ok = Scheduler.schedule_task(%{id: task.id, max_concurrency: 2})
      assert {:ok, task_run} = Accounts.TaskRuns.get_active_for_task(user.id, task.id)
      assert task_run.max_concurrency == 2
      finish_dispatch(task)
    end

    test "rejects already completed task" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Step 1", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      task = create_task(user, project)
      task = assign_workflow_to_task(user, task, workflow)
      task = mark_task_completed(task)

      result = Scheduler.schedule_task(%{id: task.id})

      assert result == {:error, :task_already_completed}
    end

    test "rejects duplicate schedule_task calls" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Step 1", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      task = create_task(user, project)
      task = assign_workflow_to_task(user, task, workflow)

      # First schedule should succeed
      result1 = Scheduler.schedule_task(%{id: task.id})
      assert result1 == :ok

      # Second schedule should fail with already_running error
      result2 = Scheduler.schedule_task(%{id: task.id})
      assert result2 == {:error, :orchestrator_already_running}
      finish_dispatch(task)
    end

    test "rejects task with missing task_id" do
      result = Scheduler.schedule_task(%{})

      assert result == {:error, :missing_task_id}
    end

    test "rejects non-existent task" do
      fake_task_id = Ecto.UUID.generate()

      result = Scheduler.schedule_task(%{id: fake_task_id})

      assert result == {:error, :task_not_found}
    end
  end

  describe "schedule_task_run/2" do
    test "admits an unassigned child through root daemon placement" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Child Step", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      root = create_task(user, project, %{title: "Root"})

      {:ok, child} =
        Accounts.Tasks.insert(user.id, project.id, %{
          title: "Child",
          description: "Child description",
          level: "task",
          priority: "medium",
          tags: [],
          parent_id: root.id
        })

      child = assign_workflow_to_task(user, child, workflow)

      {:ok, root_run} =
        Accounts.TaskRuns.insert(user.id, project.id, root.id, %{status: :executing})

      {:ok, child_run} =
        Accounts.TaskRuns.insert(user.id, project.id, child.id, %{
          status: :queued,
          parent_task_run_id: root_run.id,
          root_task_run_id: root_run.id
        })

      assert :ok = Scheduler.schedule_task_run(child.id, child_run.id)

      finish_dispatch(child)
      placed_child = Repo.get!(Sacrum.Repo.Schemas.Task, child.id)
      assert placed_child.workspace_daemon_id == root.workspace_daemon_id
    end
  end

  describe "notify_task_completed/2" do
    test "dependency discovery uses the same queries for one or many blocked or ready tasks" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      create_step(user, workflow, %{name: "Entry", step_order: 1})
      completed = create_task(user, project) |> mark_task_completed()
      pending = create_task(user, project)

      measure = fn ->
        {:ok, queries} =
          Sacrum.QueryCounter.capture(fn ->
            Scheduler.notify_task_completed(completed.id, %{})
          end)

        assert Enum.count(queries, &String.contains?(&1, "task_dependencies")) == 1
        length(queries)
      end

      baseline = measure.()

      dependents =
        for _ <- 1..8 do
          dependent = assign_workflow_to_task(user, create_task(user, project), workflow)
          add_dependency(dependent, completed)
          add_dependency(dependent, pending)
          assert measure.() == baseline
          dependent
        end

      mark_task_completed(pending)
      assert measure.() == baseline
      Enum.each(dependents, &finish_dispatch/1)
    end

    test "starts dependent task when all blockers complete" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Step 1", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      # Create task A (blocker) and task B (dependent)
      task_a = create_task(user, project, %{title: "Task A"})
      task_a = assign_workflow_to_task(user, task_a, workflow)

      task_b = create_task(user, project, %{title: "Task B"})
      task_b = assign_workflow_to_task(user, task_b, workflow)

      # Make task B depend on task A
      add_dependency(task_b, task_a)

      # Complete task A
      task_a = mark_task_completed(task_a)

      # Notify scheduler
      result = Scheduler.notify_task_completed(task_a.id, %{status: "completed"})

      assert result == :ok

      # Verify task B's orchestrator was started
      finish_dispatch(task_b)
    end

    test "does not start dependent task with incomplete blockers" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{name: "Step 1", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})

      # Create task A, B, and C where C depends on both A and B
      task_a = create_task(user, project, %{title: "Task A"})
      task_a = assign_workflow_to_task(user, task_a, workflow)

      task_b = create_task(user, project, %{title: "Task B"})
      task_b = assign_workflow_to_task(user, task_b, workflow)

      task_c = create_task(user, project, %{title: "Task C"})
      task_c = assign_workflow_to_task(user, task_c, workflow)

      # Make task C depend on both A and B
      add_dependency(task_c, task_a)
      add_dependency(task_c, task_b)

      # Complete only task A
      task_a = mark_task_completed(task_a)

      # Notify scheduler
      result = Scheduler.notify_task_completed(task_a.id, %{status: "completed"})

      assert result == :ok

      # Verify task C's orchestrator was NOT started (because task B is still incomplete)
      assert Registry.lookup(TaskRegistry, task_c.id) == []
    end

    test "handles non-existent task gracefully" do
      fake_task_id = Ecto.UUID.generate()

      result = Scheduler.notify_task_completed(fake_task_id, %{status: "completed"})

      assert result == {:error, :task_not_found}
    end
  end

  test "rescheduling a parked human input run preserves its waiting execution" do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)
    step = create_step(user, workflow, %{name: "Review", step_type: "human_input", config: %{}})
    {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: step.id})
    task = assign_workflow_to_task(user, create_task(user, project), workflow)

    assert :ok = Scheduler.schedule_task(%{id: task.id})
    await_parked(task)

    assert {:ok, %{status: :waiting} = run} =
             Accounts.TaskRuns.get_active_for_task(user.id, task.id)

    assert :ok = Scheduler.schedule_task_run(task.id, run.id)
    await_parked(task)

    execution_id = run.latest_step_execution_id

    assert [%{id: ^execution_id, status: "waiting"}] =
             Repo.all(
               from e in Sacrum.Repo.Schemas.StepExecution, where: e.task_run_id == ^run.id
             )

    assert Repo.reload!(run).status == :waiting
  end

  defp finish_dispatch(task) do
    assert [{pid, _}] = Registry.lookup(TaskRegistry, task.id)
    await_dispatch(task, pid)
    :ok = :gen_statem.stop(pid)
  end

  defp await_parked(task) do
    for {pid, _} <- Registry.lookup(TaskRegistry, task.id),
        do: await_exit(pid)
  end
end
