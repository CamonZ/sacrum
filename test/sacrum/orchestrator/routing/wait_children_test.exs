defmodule Sacrum.Orchestrator.Routing.WaitChildrenTest do
  @moduledoc """
  Tests that wait_children fan-out respects task dependencies — children
  whose blockers are not yet complete must not be dispatched at parent
  wait_children entry, while independent siblings still fan out in parallel.
  """

  use Sacrum.DataCase, async: false
  use ExUnitProperties

  import Sacrum.OrchestratorFixtures,
    only: [
      subscribe_to_dispatch: 1,
      await_exit: 1,
      create_user: 0,
      create_project: 1,
      create_workflow: 3
    ]

  alias Sacrum.Accounts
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
      assert {:advance_parent, _, []} = WaitChildren.handle_wait_children_entry(data)

      # The outgoing transition completes this execution atomically with the
      # step advance; entry only records it and keeps the run active.
      execution = waiting_execution(parent.id)
      assert execution.step_type == :wait_children

      assert execution.handoff["child_ids"] == []

      snapshot = Jason.decode!(execution.output)
      assert Enum.map(snapshot["direct_children"], & &1["id"]) == execution.handoff["child_ids"]
      assert snapshot["counts"]["total_direct_children"] == 0

      parent_run = Repo.get!(TaskRun, data.task_run_id)
      assert parent_run.latest_step_execution_id == execution.id
      refute parent_run.status == :waiting

      assert active_task_runs(completed_child_1.id) == []
      assert active_task_runs(completed_child_2.id) == []
    end

    test "a stale parked run cannot put a completed child back in the wait list" do
      ctx = setup_workflows()
      parent = create_parent(ctx)
      child = create_child(ctx, parent, "Parked child") |> complete_task()
      {:ok, child_run} = Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, child.id)
      park_at_human_input(child, child_run)

      assert {:advance_parent, _, []} =
               WaitChildren.handle_wait_children_entry(build_parent_fsm_data(ctx, parent))

      assert waiting_handoff_child_ids(parent.id) == []
    end

    test "records and starts only incomplete children" do
      ctx = setup_workflows()
      parent = create_parent(ctx)

      completed_child =
        ctx
        |> create_child(parent, "Completed Child")
        |> complete_task()

      incomplete_child = create_child(ctx, parent, "Incomplete Child")

      create_child(ctx, completed_child, "Historical branch")
      create_child(ctx, incomplete_child, "Finished nested child") |> complete_task()
      nested = create_child(ctx, incomplete_child, "Outstanding nested child")

      track_orchestrator_cleanup([parent.id, completed_child.id, incomplete_child.id])

      data = build_parent_fsm_data(ctx, parent)
      assert :ok = enter_and_schedule(data)

      assert Registry.lookup(TaskRegistry, completed_child.id) == [],
             "completed child must not be started"

      assert Registry.lookup(TaskRegistry, incomplete_child.id) != [],
             "incomplete_child should be dispatched at fan-out"

      child_ids = waiting_handoff_child_ids(parent.id)
      assert child_ids == [incomplete_child.id]

      snapshot = parent.id |> waiting_execution() |> Map.fetch!(:output) |> Jason.decode!()
      assert snapshot["snapshot_type"] == "wait_children_status"
      assert snapshot["counts"]["total_direct_children"] == 1
      assert snapshot["counts"]["direct_done"] == 0
      assert snapshot["counts"]["direct_in_flight"] == 1

      assert MapSet.new(snapshot["descendants"], & &1["id"]) ==
               MapSet.new([incomplete_child.id, nested.id])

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
      assert :ok = enter_and_schedule(data)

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
      assert :ok = enter_and_schedule(data)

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

  test "last-child completion queues the parent even while its exiting process owns the registry entry" do
    ctx = setup_workflows()
    parent = create_parent(ctx)
    child = create_child(ctx, parent, "Last child")
    data = build_parent_fsm_data(ctx, parent)
    assert {:stop_parent, _, _} = WaitChildren.handle_wait_children_entry(data)
    {:ok, _} = Registry.register(TaskRegistry, parent.id, nil)
    complete_task(child)
    assert :ok = Sacrum.Orchestrator.Scheduler.notify_task_completed(child.id, %{})
    queued = Repo.get!(TaskRun, data.task_run_id)
    assert queued.status == :queued
    assert queued.latest_step_execution_id == waiting_execution(parent.id).id
    assert :no_wake = WaitChildren.should_wake_parent(parent)
  end

  test "a child completion leaves a human-input-only parent parked" do
    ctx = setup_workflows()
    parent = create_parent(ctx)
    [run] = active_task_runs(parent.id)
    gate_run = park_at_human_input(parent, run)
    child = create_child(ctx, parent, "Child") |> complete_task()
    assert :no_wake = WaitChildren.should_wake_parent(parent)
    assert :ok = Sacrum.Orchestrator.Scheduler.notify_task_completed(child.id, %{})
    assert Repo.reload!(gate_run) == gate_run
  end

  test "a stale wait transition stops normally and preserves the newer parked cursor" do
    ctx = setup_workflows()
    parent = create_parent(ctx)
    create_child(ctx, parent, "Child")
    data = build_parent_fsm_data(ctx, parent)
    assert {:stop_parent, stale, _} = WaitChildren.handle_wait_children_entry(data)
    newer = park_at_human_input(parent, stale.task_run)
    step = parent.current_step_id
    stale = %{stale | transitions: %{step => [step]}}

    assert {:stop, :normal, ^stale} =
             Sacrum.Orchestrator.TaskOrchestrator.handle_event(
               :state_timeout,
               :run,
               :transitioning,
               stale
             )

    assert Repo.reload!(newer) == newer
    assert Repo.reload!(stale.current_execution).status == "waiting"
  end

  test "local contention retries back off and yield to scheduler recovery" do
    alias Sacrum.Orchestrator.TaskOrchestrator.Transitions
    data = %FSMData{user_id: nil, project_id: nil, task: %{}, task_run_id: Ecto.UUID.generate()}

    assert Enum.map(0..2, fn attempt ->
             next = attempt + 1

             assert {:executing, ^data, [{:state_timeout, delay, {:wait_children, ^next}}]} =
                      Transitions.handle(
                        :executing,
                        {:wait_children, :retry_entry, attempt},
                        data
                      )

             delay
           end) == [20, 40, 80]

    assert {:stopped, ^data, []} =
             Transitions.handle(:executing, {:wait_children, :retry_entry, 3}, data)
  end

  test "wake checks require a complete, well-formed child list on the current execution" do
    ctx = setup_workflows()
    parent = create_parent(ctx)
    child = create_child(ctx, parent, "Child")
    data = build_parent_fsm_data(ctx, parent)
    assert {:stop_parent, _, _} = WaitChildren.handle_wait_children_entry(data)
    complete_task(child)
    wait = waiting_execution(parent.id)

    for {handoff, outcome} <- [
          {%{}, {:error, :invalid_child_ids}},
          {%{"child_ids" => child.id}, {:error, :invalid_child_ids}},
          {%{"child_ids" => ["bad UUID"]}, {:error, :invalid_child_ids}},
          {%{"child_ids" => [Ecto.UUID.generate()]}, {:error, :child_not_found}},
          {%{"child_ids" => [child.id, child.id]}, :wake}
        ] do
      Repo.update!(Ecto.Changeset.change(Repo.reload!(wait), %{handoff: handoff}))
      assert WaitChildren.should_wake_parent(parent) == outcome
    end
  end

  test "a manual child root rolls back the whole wait and preserves both lineages" do
    ctx = setup_workflows()
    parent = create_parent(ctx)
    sibling = create_child(ctx, parent, "Sibling")
    child = create_child(ctx, parent, "Manual root")
    {:ok, manual} = Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, child.id)
    data = build_parent_fsm_data(ctx, parent)

    assert {{:error, {:child_task_run_has_manual_root, _}}, _, []} =
             WaitChildren.handle_wait_children_entry(data)

    assert is_nil(Repo.reload!(manual).parent_task_run_id)
    assert is_nil(Repo.reload!(manual).triggered_by_step_execution_id)
    assert active_task_runs(sibling.id) == []
    assert is_nil(Repo.get!(TaskRun, data.task_run_id).latest_step_execution_id)
    refute Repo.exists?(from e in StepExecution, where: e.task_id == ^parent.id)
  end

  test "a diamond unblocks the leaf only after both branches complete" do
    ctx = setup_workflows()
    parent = create_parent(ctx)

    [root, left, right, leaf] =
      children = Enum.map(~w(root left right leaf), &create_child(ctx, parent, &1))

    add_dependency(left, root)
    add_dependency(right, root)
    add_dependency(leaf, left)
    add_dependency(leaf, right)

    assert {:stop_parent, _, [{:schedule_children, [{first, _}]}]} =
             WaitChildren.handle_wait_children_entry(build_parent_fsm_data(ctx, parent))

    assert first.id == root.id

    for {child, blocked} <- [{root, [leaf.id]}, {left, [leaf.id]}, {right, []}, {leaf, []}] do
      complete_task(child)
      fresh = Enum.map(children, &Repo.reload!/1)
      snapshot = Jason.decode!(WaitChildren.snapshot_output(parent, fresh))

      assert Enum.sort(
               for row <- snapshot["direct_children"], row["state"] == "blocked", do: row["id"]
             ) ==
               Enum.sort(blocked)

      assert WaitChildren.should_wake_parent(parent) ==
               if(child == leaf, do: :wake, else: :no_wake)
    end
  end

  test "one child becoming unschedulable after commit still dispatches its sibling" do
    ctx = setup_workflows()
    parent = create_parent(ctx)
    children = Enum.map(~w(first second), &create_child(ctx, parent, &1))
    track_orchestrator_cleanup(Enum.map(children, & &1.id))
    data = build_parent_fsm_data(ctx, parent)

    assert {:stop_parent, _, [{:schedule_children, [{first, _}, {second, _}] = pairs}]} =
             WaitChildren.handle_wait_children_entry(data)

    complete_task(first)
    WaitChildren.schedule_children(pairs)
    assert Registry.lookup(TaskRegistry, second.id) != []
    assert Repo.get!(TaskRun, data.task_run_id).status == :waiting
  end

  property "entry, replay, child gates and completion agree with the dependency model" do
    ctx = setup_workflows()

    check all(
            initially_done <- list_of(boolean(), max_length: 4),
            edges <- integer(0..63),
            commands <-
              list_of(tuple({member_of([:park, :complete]), integer(0..3)}), max_length: 10),
            max_runs: 35
          ) do
      parent = create_parent(ctx)
      data = build_parent_fsm_data(ctx, parent)

      children =
        for {done?, index} <- Enum.with_index(initially_done) do
          child = create_child(ctx, parent, "Child #{index}")
          if done?, do: complete_task(child), else: child
        end

      model =
        Map.new(Enum.with_index(children), fn {child, i} ->
          blockers =
            for {other, j} <- Enum.with_index(children),
                j < i,
                Bitwise.band(edges, Bitwise.bsl(1, div(i * (i - 1), 2) + j)) != 0 do
              add_dependency(child, other)
              other.id
            end

          {child.id, %{done: child.completed_at != nil, parked: false, blockers: blockers}}
        end)

      satisfied = Enum.all?(initially_done)
      expected = if satisfied, do: :advance_parent, else: :stop_parent
      assert {^expected, _, effects} = WaitChildren.handle_wait_children_entry(data)
      scheduled = for {:schedule_children, pairs} <- effects, {task, _} <- pairs, do: task.id
      expected_ids = for {id, info} <- model, expected_state(info, model) == "in_flight", do: id
      assert Enum.sort(scheduled) == Enum.sort(expected_ids)
      execution = waiting_execution(parent.id)
      wait_ids = for {id, info} <- model, not info.done, do: id
      assert Enum.sort(execution.handoff["child_ids"]) == Enum.sort(wait_ids)
      assert_snapshot_model(Jason.decode!(execution.output), model, wait_ids)

      recovered = %{
        data
        | task_run: Repo.get!(TaskRun, data.task_run_id),
          current_execution: execution
      }

      assert WaitChildren.resume_reason(recovered) ==
               if(satisfied, do: {:wait_children, execution}, else: :children_pending)

      for child <- children do
        if model[child.id].done do
          assert active_task_runs(child.id) == []
        else
          assert [%{parent_task_run_id: parent_run, triggered_by_step_execution_id: trigger}] =
                   active_task_runs(child.id)

          assert {parent_run, trigger} == {data.task_run_id, execution.id}
        end
      end

      assert {:stale_cursor, _, []} = WaitChildren.handle_wait_children_entry(data)

      assert Repo.aggregate(
               from(e in StepExecution, where: e.task_run_id == ^data.task_run_id),
               :count
             ) == 1

      # Finish every remaining child after the generated prefix so every parked
      # parent reaches the wake condition, even for an empty command prefix.
      finish = for {_, i} <- Enum.with_index(children), do: {:complete, i}

      Enum.reduce(commands ++ finish, model, fn {command, i}, previous ->
        next = apply_child_command(command, Enum.at(children, i), previous)
        fresh = Enum.map(children, &Repo.reload!/1)
        assert_snapshot_model(Jason.decode!(WaitChildren.snapshot_output(parent, fresh)), next)
        ready = Enum.all?(next, fn {_, info} -> info.done end)

        assert WaitChildren.should_wake_parent(parent) ==
                 if(ready and not satisfied, do: :wake, else: :no_wake)

        next
      end)

      assert WaitChildren.resume_reason(recovered) == {:wait_children, execution}

      park_at_human_input(parent, Repo.get!(TaskRun, data.task_run_id))
      assert :no_wake == WaitChildren.should_wake_parent(parent)
    end
  end

  defp apply_child_command(_, nil, model), do: model

  defp apply_child_command(command, child, model) do
    info = Map.fetch!(model, child.id)

    cond do
      info.done ->
        model

      command == :complete ->
        complete_task(child)
        [run] = active_task_runs(child.id)
        Repo.update!(TaskRun.update_changeset(run, %{status: :completed}))
        Map.put(model, child.id, %{info | done: true, parked: false})

      info.parked ->
        model

      true ->
        [run] = active_task_runs(child.id)
        park_at_human_input(child, run)
        Map.put(model, child.id, %{info | parked: true})
    end
  end

  defp park_at_human_input(task, run) do
    {:ok, gate} =
      Accounts.StepExecutions.insert(task.user_id, %{
        task_id: task.id,
        task_run_id: run.id,
        project_id: task.project_id,
        workflow_id: task.workflow_id,
        step_name: "Review",
        step_type: :human_input,
        status: "waiting"
      })

    Repo.update!(
      TaskRun.update_changeset(run, %{status: :waiting, latest_step_execution_id: gate.id})
    )
  end

  defp expected_state(info, model) do
    cond do
      info.done -> "done"
      Enum.any?(info.blockers, &(not model[&1].done)) -> "blocked"
      info.parked -> "parked"
      true -> "in_flight"
    end
  end

  defp assert_snapshot_model(snapshot, model, direct_ids \\ nil) do
    expected = Map.new(model, fn {id, info} -> {id, expected_state(info, model)} end)

    expected = if direct_ids, do: Map.take(expected, direct_ids), else: expected

    for {rows, prefix, total} <- [
          {"direct_children", "direct", "total_direct_children"},
          {"descendants", "descendants", "total_descendants"}
        ] do
      assert Map.new(snapshot[rows], &{&1["id"], &1["state"]}) == expected
      assert snapshot["counts"][total] == map_size(expected)

      for state <- ~w(done blocked parked in_flight) do
        assert snapshot["counts"]["#{prefix}_#{state}"] ==
                 Enum.count(expected, fn {_, s} -> s == state end)
      end
    end
  end

  # ===== Helpers =====

  describe "handle_wait_children_entry/1 with a fork directive" do
    test "every new child run forks the parent conversation independently" do
      ctx = setup_workflows()
      parent = create_parent(ctx)
      %{plan: plan, turn: turn} = fork_from_plan(ctx, parent)
      subscribe_to_dispatch(parent)
      first = create_child(ctx, parent, "First Child")
      second = create_child(ctx, parent, "Second Child")
      track_orchestrator_cleanup([parent.id, first.id, second.id])

      data = build_parent_fsm_data(ctx, parent)
      assert :ok = enter_and_schedule(data)

      for child <- [first, second] do
        assert [%TaskRun{entry_session: entry}] = active_task_runs(child.id)

        assert entry == %{
                 "mode" => "fork",
                 "step_id" => plan.id,
                 "task_run_id" => data.task_run_id
               }

        child_id = child.id

        assert_receive %Phoenix.Socket.Broadcast{
                         event: "run_step",
                         payload: %{task_id: ^child_id, id: execution_id}
                       },
                       2000

        execution = Repo.get!(StepExecution, execution_id)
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

      human_workflow = create_workflow(ctx.user, ctx.project, %{name: "Human Child Workflow"})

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

      assert :ok = enter_and_schedule(build_parent_fsm_data(ctx, parent))

      for {pid, _} <- Registry.lookup(TaskRegistry, child.id) do
        await_exit(pid)
      end

      run = Repo.get_by!(TaskRun, task_id: child.id)
      assert run.status == :failed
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

  # These integration cases also exercise the post-commit fan-out.
  defp enter_and_schedule(data) do
    assert {:stop_parent, _, effects} = WaitChildren.handle_wait_children_entry(data)
    for {:schedule_children, children} <- effects, do: WaitChildren.schedule_children(children)
    :ok
  end

  defp setup_workflows do
    user = create_user()
    project = create_project(user)

    # Parent workflow: starts with a wait_children step
    parent_workflow = create_workflow(user, project, %{name: "Parent Workflow"})
    parent_step = create_wait_children_step(user, parent_workflow)

    {:ok, parent_workflow} =
      Accounts.Workflows.update(parent_workflow, %{initial_step_id: parent_step.id})

    # Child workflow: a long-running execute step so child orchestrators
    # remain registered and observable after dispatch.
    child_workflow = create_workflow(user, project, %{name: "Child Workflow"})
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
      for id <- task_ids, {pid, _} <- Registry.lookup(TaskRegistry, id) do
        # A synchronous stop lets the FSM finish its current database operation.
        try do
          :gen_statem.stop(pid)
        catch
          :exit, {:noproc, _} -> :ok
          :exit, {:normal, _} -> :ok
        end
      end
    end)
  end
end
