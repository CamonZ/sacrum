defmodule Sacrum.Orchestrator.Routing.WaitChildrenTest do
  @moduledoc """
  Tests that wait_children fan-out respects task dependencies — children
  whose blockers are not yet complete must not be dispatched at parent
  wait_children entry, while independent siblings still fan out in parallel.
  """

  use Sacrum.DataCase, async: false

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator
  alias Sacrum.Orchestrator.TaskCompletion
  alias Sacrum.Orchestrator.{FSMData, TaskRegistry}
  alias Sacrum.Orchestrator.Routing.WaitChildren
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus

  import Ecto.Query

  describe "handle_wait_children_entry/1 with dependencies" do
    test "advances immediately when all children are completed and not parked" do
      ctx = setup_workflows()
      parent = create_parent(ctx)

      completed_child_1 =
        ctx
        |> create_child(parent, "Completed Child 1")
        |> complete_task()

      completed_child_2 =
        ctx
        |> create_child(parent, "Completed Child 2")
        |> complete_task()

      track_orchestrator_cleanup([parent.id, completed_child_1.id, completed_child_2.id])

      data = build_parent_fsm_data(ctx, parent)
      assert {:advance_parent, _} = WaitChildren.handle_wait_children_entry(data)

      # The outgoing transition completes this execution atomically with the
      # step advance; entry only records it and keeps the run active.
      execution = waiting_execution(parent.id)
      assert execution.step_type == :wait_children

      assert Enum.sort(execution.handoff["child_ids"]) ==
               Enum.sort([completed_child_1.id, completed_child_2.id])

      snapshot = Jason.decode!(execution.output)
      assert snapshot["counts"]["total_direct_children"] == 2
      assert snapshot["counts"]["direct_done"] == 2

      assert snapshot["direct_children"]
             |> Enum.map(& &1["state"])
             |> Enum.sort() == ["done", "done"]

      parent_run = Repo.get!(TaskRun, data.task_run_id)
      assert parent_run.latest_step_execution_id == execution.id
      refute parent_run.status == :waiting

      assert active_task_runs(completed_child_1.id) == []
      assert active_task_runs(completed_child_2.id) == []
    end

    test "does not advance when a completed child still has a waiting execution" do
      ctx = setup_workflows()
      parent = create_parent(ctx)

      completed_child =
        ctx
        |> create_child(parent, "Parked Completed Child")
        |> complete_task()

      {:ok, _waiting_execution} =
        Accounts.StepExecutions.insert(ctx.user.id, %{
          "task_id" => completed_child.id,
          "project_id" => ctx.project.id,
          "workflow_id" => ctx.child_workflow.id,
          "step_name" => "child_wait",
          "status" => "waiting"
        })

      track_orchestrator_cleanup([parent.id, completed_child.id])

      data = build_parent_fsm_data(ctx, parent)
      assert {:stop_parent, _} = WaitChildren.handle_wait_children_entry(data)

      assert Repo.exists?(
               from(e in StepExecution,
                 where: e.task_id == ^parent.id and e.status == "waiting"
               )
             )
    end

    test "keeps completed children in handoff but starts only incomplete children" do
      ctx = setup_workflows()
      parent = create_parent(ctx)

      completed_child =
        ctx
        |> create_child(parent, "Completed Child")
        |> complete_task()

      incomplete_child = create_child(ctx, parent, "Incomplete Child")

      track_orchestrator_cleanup([parent.id, completed_child.id, incomplete_child.id])

      data = build_parent_fsm_data(ctx, parent)
      assert {:stop_parent, _} = WaitChildren.handle_wait_children_entry(data)

      Process.sleep(80)

      assert Registry.lookup(TaskRegistry, completed_child.id) == [],
             "completed_child must remain in handoff but must not be started"

      assert Registry.lookup(TaskRegistry, incomplete_child.id) != [],
             "incomplete_child should be dispatched at fan-out"

      child_ids = waiting_handoff_child_ids(parent.id)
      assert Enum.sort(child_ids) == Enum.sort([completed_child.id, incomplete_child.id])

      snapshot = parent.id |> waiting_execution() |> Map.fetch!(:output) |> Jason.decode!()
      assert snapshot["snapshot_type"] == "wait_children_status"
      assert snapshot["counts"]["total_direct_children"] == 2
      assert snapshot["counts"]["direct_done"] == 1
      assert snapshot["counts"]["direct_in_flight"] == 1

      assert active_task_runs(completed_child.id) == []
      assert [%TaskRun{status: status}] = active_task_runs(incomplete_child.id)
      assert status in [:queued, :executing]
    end

    test "dispatches only children whose blockers are complete" do
      ctx = setup_workflows()
      parent = create_parent(ctx)

      # child2 depends on child1; child1 has no blockers
      child1 = create_child(ctx, parent, "Child 1")
      child2 = create_child(ctx, parent, "Child 2")
      add_dependency(child2, child1)

      track_orchestrator_cleanup([parent.id, child1.id, child2.id])

      data = build_parent_fsm_data(ctx, parent)
      assert {:stop_parent, _} = WaitChildren.handle_wait_children_entry(data)

      Process.sleep(80)

      # child1 has no blockers, so it should be dispatched
      assert Registry.lookup(TaskRegistry, child1.id) != [],
             "child1 (no blockers) should have its orchestrator started"

      # child2 depends on child1 which is not yet completed -> must NOT be started
      assert Registry.lookup(TaskRegistry, child2.id) == [],
             "child2 (blocked by child1) must NOT have its orchestrator started"

      # The waiting StepExecution still captures both child_ids so the parent
      # waits for every child regardless of dispatch order.
      child_ids = waiting_handoff_child_ids(parent.id)
      assert Enum.sort(child_ids) == Enum.sort([child1.id, child2.id])
    end

    test "fans out independent siblings in parallel and defers blocked children" do
      ctx = setup_workflows()
      parent = create_parent(ctx)

      # 3 children:
      # - independent_a: no deps -> should start
      # - independent_b: no deps -> should start (parallel sibling)
      # - dependent_c: depends on independent_a -> must NOT start now
      independent_a = create_child(ctx, parent, "Independent A")
      independent_b = create_child(ctx, parent, "Independent B")
      dependent_c = create_child(ctx, parent, "Dependent C")
      add_dependency(dependent_c, independent_a)

      track_orchestrator_cleanup([
        parent.id,
        independent_a.id,
        independent_b.id,
        dependent_c.id
      ])

      data = build_parent_fsm_data(ctx, parent)
      assert {:stop_parent, _} = WaitChildren.handle_wait_children_entry(data)

      scheduler = Sacrum.Orchestrator.Scheduler
      send(scheduler, :recover_runs)
      :sys.get_state(scheduler)

      assert Registry.lookup(TaskRegistry, independent_a.id) != [],
             "independent_a should be dispatched at fan-out"

      assert Registry.lookup(TaskRegistry, independent_b.id) != [],
             "independent_b should be dispatched in parallel with independent_a"

      assert Registry.lookup(TaskRegistry, dependent_c.id) == [],
             "dependent_c must wait for independent_a to complete before starting"

      child_ids = waiting_handoff_child_ids(parent.id)

      assert Enum.sort(child_ids) ==
               Enum.sort([independent_a.id, independent_b.id, dependent_c.id])
    end
  end

  # ===== Helpers =====

  describe "handle_wait_children_entry/1 with a fork directive" do
    test "every new child run forks the parent conversation independently" do
      ctx = setup_workflows()
      parent = create_parent(ctx)
      %{plan: plan, turn: turn} = fork_from_plan(ctx, parent)
      first = create_child(ctx, parent, "First Child")
      second = create_child(ctx, parent, "Second Child")
      track_orchestrator_cleanup([parent.id, first.id, second.id])

      data = build_parent_fsm_data(ctx, parent)
      assert {:stop_parent, _} = WaitChildren.handle_wait_children_entry(data)

      for child <- [first, second] do
        assert [%TaskRun{entry_session: entry}] = active_task_runs(child.id)

        assert entry == %{
                 "mode" => "fork",
                 "step_id" => plan.id,
                 "task_run_id" => data.task_run_id
               }

        execution = await_execution(child.id)
        assert execution.resume_session_id == "native-plan"
        assert execution.forked_from_execution_id == turn.id
        assert execution.conversation_root_execution_id == execution.id
        assert execution.task_run_id != data.task_run_id
      end

      # The children add no turns to the parent run's conversation.
      assert [%StepExecution{id: turn_id}] =
               Repo.all(
                 from(e in StepExecution,
                   where: e.task_run_id == ^data.task_run_id and e.status == "completed"
                 )
               )

      assert turn_id == turn.id
    end

    test "a child whose entry step is not llm_inference fails instead of dropping the fork" do
      ctx = setup_workflows()
      parent = create_parent(ctx)
      fork_from_plan(ctx, parent)

      human_workflow = create_workflow(ctx.user, ctx.project, "Human Child Workflow")

      {:ok, human_step} =
        Accounts.WorkflowSteps.insert(
          ctx.user.id,
          workflow_step_attrs(%{
            "name" => "Review",
            "step_order" => 1,
            "step_type" => "human_input",
            "workflow_id" => human_workflow.id,
            "project_id" => human_workflow.project_id
          })
        )

      {:ok, human_workflow} =
        Accounts.Workflows.update(human_workflow, %{initial_step_id: human_step.id})

      child = create_child(%{ctx | child_workflow: human_workflow}, parent, "Human Child")
      track_orchestrator_cleanup([parent.id, child.id])

      assert {:stop_parent, _} =
               WaitChildren.handle_wait_children_entry(build_parent_fsm_data(ctx, parent))

      run = await_run_status(child.id, :failed)
      assert run.outcome_kind == "dispatch_failed"
      assert run.outcome_context["reason"] == human_step.id
      assert Repo.all(from(e in StepExecution, where: e.task_id == ^child.id)) == []
    end
  end

  # Adds a completed plan turn to the parent run and has the parent's
  # wait_children step fork it.
  defp fork_from_plan(ctx, parent) do
    {:ok, plan} =
      Accounts.WorkflowSteps.insert(
        ctx.user.id,
        workflow_step_attrs(%{
          "name" => "Plan",
          "step_order" => 2,
          "step_type" => "llm_inference",
          "workflow_id" => ctx.parent_workflow.id,
          "project_id" => ctx.project.id,
          "config" => %{"prompt" => "Plan the children"}
        })
      )

    {:ok, _wait} =
      Accounts.WorkflowSteps.update(ctx.parent_step, %{
        "config" => %{"session" => %{"mode" => "fork", "step_id" => plan.id}}
      })

    {:ok, parent_run} = Accounts.TaskRuns.get_active_for_task(ctx.user.id, parent.id)

    {:ok, turn} =
      Accounts.StepExecutions.insert(ctx.user.id, %{
        task_id: parent.id,
        task_run_id: parent_run.id,
        project_id: ctx.project.id,
        workflow_id: ctx.parent_workflow.id,
        step_id: plan.id,
        step_name: plan.name,
        step_type: :llm_inference,
        harness: plan.harness,
        status: "completed"
      })

    turn =
      turn
      |> Ecto.Changeset.change(
        native_session_id: "native-plan",
        conversation_root_execution_id: turn.id
      )
      |> Repo.update!()

    %{plan: plan, turn: turn}
  end

  defp await_execution(task_id, attempts \\ 50) do
    case Repo.one(from(e in StepExecution, where: e.task_id == ^task_id, limit: 1)) do
      %StepExecution{} = execution ->
        execution

      nil when attempts > 0 ->
        Process.sleep(20)
        await_execution(task_id, attempts - 1)

      nil ->
        flunk("no execution dispatched for task #{task_id}")
    end
  end

  defp await_run_status(task_id, status, attempts \\ 50) do
    case Repo.one(from(r in TaskRun, where: r.task_id == ^task_id, limit: 1)) do
      %TaskRun{status: ^status} = run ->
        run

      _run when attempts > 0 ->
        Process.sleep(20)
        await_run_status(task_id, status, attempts - 1)

      run ->
        flunk("task run for #{task_id} did not reach #{status}: #{inspect(run)}")
    end
  end

  defp setup_workflows do
    user = create_user()
    project = create_project(user)

    # Parent workflow: starts with a wait_children step
    parent_workflow = create_workflow(user, project, "Parent Workflow")
    parent_step = create_wait_children_step(user, parent_workflow)

    {:ok, parent_workflow} =
      Accounts.Workflows.update(parent_workflow, %{initial_step_id: parent_step.id})

    # Child workflow: a long-running execute step so child orchestrators
    # remain registered and observable after dispatch.
    child_workflow = create_workflow(user, project, "Child Workflow")
    child_step = create_execute_step(user, child_workflow)

    {:ok, child_workflow} =
      Accounts.Workflows.update(child_workflow, %{initial_step_id: child_step.id})

    %{
      user: user,
      project: project,
      parent_workflow: parent_workflow,
      parent_step: parent_step,
      child_workflow: child_workflow
    }
  end

  defp create_parent(ctx) do
    parent = create_task(ctx.user, ctx.project, %{title: "Parent"})
    parent = assign_workflow(parent, ctx.parent_workflow)
    {:ok, _parent_run} = Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, parent.id)
    parent
  end

  defp create_child(ctx, parent, title) do
    {:ok, child} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: title})
    child = assign_workspace(child, ctx.user.id)
    {:ok, child} = Accounts.Tasks.update(child, %{parent_id: parent.id})

    {:ok, child} =
      Accounts.Tasks.update(child, %{
        workspace: %{
          daemon_id: Sacrum.Repo.Schemas.Task.workspace_daemon(parent),
          worktree_path: Sacrum.Repo.Schemas.Task.workspace_worktree(child)
        }
      })

    assign_workflow(child, ctx.child_workflow)
  end

  defp build_parent_fsm_data(ctx, parent) do
    {:ok, parent_run} = Accounts.TaskRuns.get_active_for_task(ctx.user.id, parent.id)
    workflow = Repo.preload(ctx.parent_workflow, :workflow_steps)

    steps =
      workflow.workflow_steps
      |> Enum.map(&{&1.id, &1})
      |> Map.new()

    %FSMData{
      user_id: ctx.user.id,
      project_id: ctx.project.id,
      task: parent,
      task_run_id: parent_run.id,
      workflow: workflow,
      steps: steps,
      transitions: %{},
      slot_id: nil,
      pending_handoff: nil,
      current_execution_id: nil
    }
  end

  defp create_user do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Repo.Users.insert(%{
        email: "wait-children-#{suffix}@example.com",
        username: "waitchildren#{suffix}",
        password: "password123"
      })

    user
  end

  defp create_project(user) do
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "WC Project"})
    project
  end

  defp create_workflow(user, project, name) do
    {:ok, workflow} =
      Accounts.Workflows.insert(user.id, project.id, %{
        name: name
      })

    workflow
  end

  defp create_wait_children_step(user, workflow) do
    {:ok, step} =
      Accounts.WorkflowSteps.insert(
        user.id,
        workflow_step_attrs(%{
          "name" => "Wait Children",
          "step_order" => 1,
          "step_type" => "wait_children",
          "workflow_id" => workflow.id,
          "project_id" => workflow.project_id
        })
      )

    step
  end

  defp create_execute_step(user, workflow) do
    {:ok, step} =
      Accounts.WorkflowSteps.insert(
        user.id,
        workflow_step_attrs(%{
          "name" => "Execute",
          "step_order" => 1,
          "step_type" => "llm_inference",
          "workflow_id" => workflow.id,
          "project_id" => workflow.project_id,
          "config" => %{
            "agents" => ["test"],
            "skills" => ["test"],
            "agent_config" => %{"model" => "test-model"}
          }
        })
      )

    step
  end

  defp create_task(user, project, attrs) do
    base = %{
      title: "Task",
      description: "x",
      level: "task",
      priority: "medium",
      tags: ["test"]
    }

    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, Map.merge(base, attrs))
    assign_workspace(task, user.id)
  end

  defp assign_workflow(task, workflow) do
    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end

  defp add_dependency(task, depends_on) do
    {:ok, _} = Repo.TaskDependencies.add_dependency(task, depends_on)
  end

  defp complete_task(task) do
    {:ok, task} = Repo.update(TaskCompletion.completion_changeset(task))
    task
  end

  defp waiting_handoff_child_ids(parent_id) do
    parent_id
    |> waiting_execution()
    |> Map.get(:handoff, %{})
    |> Map.get("child_ids", [])
  end

  defp waiting_execution(parent_id) do
    Repo.one!(
      from(e in StepExecution,
        where: e.task_id == ^parent_id and e.status == "waiting",
        order_by: [desc: e.inserted_at],
        limit: 1
      )
    )
  end

  defp active_task_runs(task_id) do
    Repo.all(
      from(tr in TaskRun,
        where: tr.task_id == ^task_id and tr.status in ^TaskRunStatus.active_statuses(),
        order_by: [asc: tr.inserted_at]
      )
    )
  end

  defp track_orchestrator_cleanup(task_ids) do
    on_exit(fn ->
      Enum.each(task_ids, fn id ->
        try do
          Orchestrator.stop(id)
        catch
          :exit, _ -> :ok
        end
      end)
    end)
  end
end
