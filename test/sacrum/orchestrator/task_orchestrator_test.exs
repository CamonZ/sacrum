defmodule Sacrum.Orchestrator.TaskOrchestratorTest do
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures,
    only: [
      subscribe_to_dispatch: 1,
      start_orchestrator!: 2,
      start_orchestrator!: 3,
      await_dispatch: 2,
      await_exit: 1,
      create_user: 0,
      create_project: 1,
      create_workflow: 2,
      create_step: 3,
      create_workflow: 3,
      create_transition: 3
    ]

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{ExecutionPool, FSMData, Retry, TaskOrchestrator}

  alias Sacrum.Orchestrator.Routing.WaitChildren
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias Sacrum.Repo.TaskDependencies

  # ===== Setup helpers =====

  defp create_task(user, project, attrs \\ %{}) do
    {:ok, daemon, bootstrap} = Sacrum.Repo.Daemons.create(user.id)

    {:ok, _daemon, _reconnect} =
      Sacrum.Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap)

    default_attrs = %{
      title: "Test Task",
      description: "Test description",
      level: "task",
      priority: "medium",
      tags: ["test"],
      workspace: %{daemon_id: daemon.id, worktree_path: "/tmp/orchestrator-task"}
    }

    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, Map.merge(default_attrs, attrs))
    :ok = connect_daemon(Sacrum.Repo.Schemas.Task.workspace_daemon(task), user.id)
    :ok = subscribe_to_dispatch(task)
    task
  end

  defp assign_workflow_to_task(task, workflow) do
    {:ok, updated_task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)
    updated_task
  end

  defp intra_route_config(destination_id) do
    %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [
        %{
          "id" => "approved",
          "when" => %{
            "ref" => "previous_output.route.result",
            "op" => "eq",
            "value" => "approved"
          },
          "transition" => %{"type" => "intra_workflow", "step_id" => destination_id}
        }
      ],
      "default" => %{
        "transition" => %{"type" => "intra_workflow", "step_id" => destination_id}
      }
    }
  end

  defp inter_route_config(destination_workflow_id) do
    %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [
        %{
          "id" => "approved",
          "when" => %{
            "ref" => "previous_output.route.result",
            "op" => "eq",
            "value" => "approved"
          },
          "transition" => %{
            "type" => "inter_workflow",
            "workflow_id" => destination_workflow_id
          }
        }
      ],
      "default" => %{
        "transition" => %{
          "type" => "inter_workflow",
          "workflow_id" => destination_workflow_id
        }
      }
    }
  end

  defp predecessor_schema(result_values) do
    %{
      "type" => "object",
      "properties" => %{
        "route" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["result", "handoff"],
          "properties" => %{
            "result" => %{"type" => "string", "enum" => result_values},
            "handoff" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => [],
              "properties" => %{}
            }
          }
        }
      },
      "required" => ["route"],
      "additionalProperties" => false
    }
  end

  defp setup_linear_workflow(opts) do
    step_count = Keyword.get(opts, :step_count, 3)
    finish_last_step = Keyword.get(opts, :finish_last_step, true)

    user = create_user()
    project = create_project(user)

    step_attrs =
      for index <- 1..step_count do
        type_attrs =
          cond do
            index == step_count and finish_last_step ->
              %{"step_type" => "finish"}

            index > 1 and opts[:promptless_after_first] ->
              %{
                "step_type" => "execute",
                "config" => %{"script" => "42", "output_schema" => %{"type" => "integer"}}
              }

            true ->
              %{"step_type" => "llm_inference"}
          end

        Map.put(type_attrs, "name", "step_#{index}")
      end

    {workflow, steps} =
      Sacrum.OrchestratorFixtures.linear_workflow_fixture(user, project, step_attrs)

    task = create_task(user, project)
    task = assign_workflow_to_task(task, workflow)

    %{user: user, project: project, workflow: workflow, steps: steps, task: task}
  end

  # ===== FSM interaction helpers =====

  defp await_registered_exit(task) do
    for {pid, _} <- Registry.lookup(Sacrum.Orchestrator.TaskRegistry, task.id),
        do: await_exit(pid)
  end

  defp cleanup_spawned_orchestrators(task_ids) do
    Enum.each(task_ids, fn task_id ->
      case Registry.lookup(Sacrum.Orchestrator.TaskRegistry, task_id) do
        [] ->
          :ok

        [{pid, _}] ->
          Sacrum.Orchestrator.TaskFSMSupervisor.terminate_child(pid)
          await_exit(pid)
      end
    end)
  end

  defp simulate_daemon_completion(task_id, _project_id, output \\ "step completed") do
    execution = get_latest_started_execution(task_id)

    # Simulate what the daemon does: update status to "completed" with output
    {:ok, updated} =
      execution
      |> StepExecution.update_changeset(%{status: "completed", output: output})
      |> Repo.update()

    Sacrum.Orchestrator.ExecutionEvents.broadcast_status_changed(updated)

    updated
  end

  defp simulate_daemon_failure(task_id, _project_id) do
    execution = get_latest_started_execution(task_id)

    {:ok, updated} =
      execution
      |> StepExecution.update_changeset(%{status: "failed", output: "daemon error"})
      |> Repo.update()

    Sacrum.Orchestrator.ExecutionEvents.broadcast_status_changed(updated)

    updated
  end

  defp get_latest_started_execution(task_id) do
    from(e in StepExecution,
      where: e.task_id == ^task_id and e.status == "started",
      order_by: [desc: e.inserted_at],
      limit: 1
    )
    |> Repo.one!()
  end

  defp get_all_executions(task_id) do
    from(e in StepExecution,
      where: e.task_id == ^task_id,
      order_by: [asc: e.inserted_at]
    )
    |> Repo.all()
  end

  defp reload_task(task) do
    Repo.get!(Sacrum.Repo.Schemas.Task, task.id)
  end

  defp latest_task_run(task_id) do
    Repo.one!(
      from(tr in TaskRun,
        where: tr.task_id == ^task_id,
        order_by: [desc: tr.inserted_at, desc: tr.id],
        limit: 1
      )
    )
  end

  # ===== Tests =====

  # Enumerate durable crash cuts in A -> B -> finish. The oracle is the
  # workflow itself: every cut must converge on exactly the same two attempts.
  for cut <- [:completion_committed, :signal_lost, :task_advanced, :successor_created] do
    @cut cut
    test "reconciliation converges after #{cut}" do
      assert_recovery_after(@cut)
    end
  end

  defp assert_recovery_after(cut) do
    %{user: user, task: task, steps: [a, b, finish]} = setup_linear_workflow(step_count: 3)

    for {step, marker} <- [{a, "A"}, {b, "B"}] do
      {:ok, _step} =
        Accounts.WorkflowSteps.update(step, %{config: %{"prompt" => marker}})
    end

    pid = start_orchestrator!(task, user)
    first_command = await_command("A")
    first = get_latest_started_execution(task.id)
    run_id = first.task_run_id

    earlier_deliveries =
      case cut do
        :successor_created ->
          simulate_daemon_completion(task.id, task.project_id)
          b_command = await_command("B")
          :gen_statem.stop(pid)
          [first_command, b_command]

        cut ->
          if cut != :signal_lost, do: :gen_statem.stop(pid)

          first
          |> StepExecution.update_changeset(%{status: "completed", output: "A"})
          |> Repo.update!()

          if cut == :task_advanced do
            task |> Ecto.Changeset.change(current_step_id: b.id) |> Repo.update!()
            first |> Ecto.Changeset.change(advanced_at: DateTime.utc_now()) |> Repo.update!()
          end

          [first_command]
      end

    preexisting_ids = Enum.map(get_all_executions(task.id), & &1.id)
    scheduler = Sacrum.Orchestrator.Scheduler
    for _ <- 1..4, do: send(scheduler, :recover_runs)
    :sys.get_state(scheduler)
    recovered_command = await_command("B")
    [original, successor] = get_all_executions(task.id)
    assert original.id == first.id
    assert [original.step_id, successor.step_id] == [a.id, b.id]
    assert original.advanced_at
    assert successor.status == "started"
    assert successor.task_run_id == run_id
    assert Enum.take([original.id, successor.id], length(preexisting_ids)) == preexisting_ids

    [{recovered, _}] = Registry.lookup(Sacrum.Orchestrator.TaskRegistry, task.id)
    simulate_daemon_completion(task.id, task.project_id)
    await_exit(recovered)
    assert reload_task(task).current_step_id == finish.id
    assert latest_task_run(task.id).id == run_id
    assert latest_task_run(task.id).status == :completed
    assert Enum.map(get_all_executions(task.id), & &1.id) == [original.id, successor.id]
    deliveries = earlier_deliveries ++ [recovered_command | delivered_commands()]
    effects = Enum.uniq_by(deliveries, & &1.id)
    assert Enum.map(effects, & &1.prompt) == ["A", "B"]
    assert Enum.map(effects, & &1.id) == [original.id, successor.id]

    if cut == :successor_created,
      do: assert(Enum.count(deliveries, &(&1.id == successor.id)) == 2)
  end

  defp await_command(prompt) do
    assert_receive %Phoenix.Socket.Broadcast{
                     event: "run_step",
                     payload: %{prompt: ^prompt} = command
                   },
                   2_000

    command
  end

  # A daemon durably claims an execution ID before launching its command.
  defp delivered_commands do
    receive do
      %Phoenix.Socket.Broadcast{event: "run_step", payload: command} ->
        [command | delivered_commands()]
    after
      0 -> []
    end
  end

  describe "single-step workflow" do
    test "completes a single finish step without dispatching it" do
      %{user: user, project: _project, task: task} =
        setup_linear_workflow(step_count: 1)

      pid = start_orchestrator!(task, user)
      await_exit(pid)

      task = reload_task(task)
      assert task.completed_at != nil

      executions = get_all_executions(task.id)
      assert executions == []

      task_run = latest_task_run(task.id)
      assert task_run.status == :completed
      assert task_run.latest_step_execution_id == nil
      assert %DateTime{} = task_run.ended_at
      assert {:error, :not_found} = Accounts.TaskRuns.get_active_for_task(user.id, task.id)
    end

    test "uses the root TaskRun scope when requesting an execution slot" do
      %{user: user, task: task} = setup_linear_workflow(step_count: 2)

      {:ok, task_run} =
        Accounts.TaskRuns.insert(user.id, task.project_id, task.id, %{
          status: :queued,
          max_concurrency: 1
        })

      pid = start_orchestrator!(task, user, task_run_id: task_run.id)

      await_dispatch(task, pid)

      assert ExecutionPool.pool_status().in_use_by_scope == %{task_run.id => 1}

      ref = Process.monitor(pid)
      :ok = :gen_statem.stop(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2000

      assert ExecutionPool.pool_status().in_use_by_scope == %{}
    end
  end

  describe "multi-step prompted continuation workflow" do
    test "persists configured structured output before advancing" do
      %{user: user, project: project, steps: [s1, s2, _s3], task: task} =
        setup_linear_workflow(step_count: 3)

      output_schema = %{
        "type" => "object",
        "properties" => %{"result" => %{"type" => "string"}},
        "required" => ["result"],
        "additionalProperties" => false
      }

      assert {:ok, _updated_step} =
               Accounts.WorkflowSteps.update(
                 s1,
                 %{
                   config: %{"output_schema" => output_schema},
                   persistence_options: %{"artifact" => %{"logical_name" => "step_result"}}
                 }
               )

      pid = start_orchestrator!(task, user)
      execution_id = await_dispatch(task, pid)

      simulate_daemon_completion(task.id, project.id, ~s({"result":"ready"}))

      await_dispatch(task, pid)
      assert reload_task(task).current_step_id == s2.id

      assert [
               %{
                 filename: "step_result.json",
                 body: ~s({"result":"ready"}),
                 logical_name: "step_result",
                 producing_execution_id: ^execution_id
               }
             ] =
               Accounts.Artifacts.list_for_subject(user.id, project.id, "task", task.id)

      simulate_daemon_completion(task.id, project.id, ~s({"result":"unpersisted"}))
      await_exit(pid)

      assert [%{revision: 1, body: ~s({"result":"ready"}), producing_execution_id: ^execution_id}] =
               Accounts.Artifacts.list_for_subject(user.id, project.id, "task", task.id)
    end

    test "fails without advancing when configured structured output cannot be persisted" do
      %{user: user, project: _project, steps: [s1, _s2], task: task} =
        setup_linear_workflow(step_count: 2, finish_last_step: false)

      output_schema = %{
        "type" => "object",
        "properties" => %{"result" => %{"type" => "string"}},
        "required" => ["result"],
        "additionalProperties" => false
      }

      assert {:ok, _updated_step} =
               Accounts.WorkflowSteps.update(
                 s1,
                 %{
                   config: %{"output_schema" => output_schema},
                   persistence_options: %{"artifact" => %{"logical_name" => "step_result"}}
                 }
               )

      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)
      simulate_daemon_completion(task.id, task.project_id, "not json")
      await_exit(pid)

      assert reload_task(task).current_step_id == s1.id
      assert latest_task_run(task.id).status == :failed
      assert [] = Accounts.Artifacts.list_for_subject(user.id, task.project_id, "task", task.id)
    end

    test "replaces an existing artifact when the task logical name already exists" do
      %{user: user, project: project, steps: [s1, s2], task: task} =
        setup_linear_workflow(step_count: 2, finish_last_step: false)

      output_schema = %{
        "type" => "object",
        "properties" => %{"result" => %{"type" => "string"}},
        "required" => ["result"],
        "additionalProperties" => false
      }

      assert {:ok, _updated_step} =
               Accounts.WorkflowSteps.update(
                 s1,
                 %{
                   config: %{"output_schema" => output_schema},
                   persistence_options: %{"artifact" => %{"logical_name" => "step_result"}}
                 }
               )

      assert {:ok, %{artifact: existing}} =
               Accounts.Artifacts.create_and_link(
                 user.id,
                 project.id,
                 %{filename: "existing.json", body: ~s({"result":"existing"})},
                 %{subject_type: "task", subject_id: task.id, logical_name: "step_result"}
               )

      pid = start_orchestrator!(task, user)
      execution_id = await_dispatch(task, pid)
      simulate_daemon_completion(task.id, project.id, ~s({"result":"ready"}))
      await_dispatch(task, pid)

      assert reload_task(task).current_step_id == s2.id
      assert latest_task_run(task.id).status in [:executing, :queued]

      assert [%{logical_name: "step_result", filename: "step_result.json", body: body}] =
               Accounts.Artifacts.list_for_subject(user.id, project.id, "task", task.id)

      assert Jason.decode!(body) == %{"result" => "ready"}

      assert {:ok,
              [
                %{revision: 2, body: ^body, producing_execution_id: ^execution_id},
                %{
                  revision: 1,
                  filename: "existing.json",
                  body: ~s({"result":"existing"}),
                  producing_execution_id: nil
                }
              ]} = Accounts.Artifacts.list_revisions(user.id, existing.id)

      :gen_statem.stop(pid)
    end

    for step_count <- [2, 3, 5] do
      test "a #{step_count}-step linear run dispatches each work step once and finishes at the sink" do
        %{user: user, project: project, task: task, steps: steps} =
          setup_linear_workflow(step_count: unquote(step_count))

        {work_steps, [finish]} = Enum.split(steps, -1)
        pid = start_orchestrator!(task, user)

        for step <- work_steps do
          execution_id = await_dispatch(task, pid)
          assert reload_task(task).current_step_id == step.id
          assert get_latest_started_execution(task.id).id == execution_id
          simulate_daemon_completion(task.id, project.id)
        end

        await_exit(pid)
        assert reload_task(task).current_step_id == finish.id
        assert %DateTime{} = reload_task(task).completed_at
        assert latest_task_run(task.id).status == :completed

        assert Enum.map(get_all_executions(task.id), &{&1.step_id, &1.status}) ==
                 Enum.map(work_steps, &{&1.id, "completed"})
      end
    end
  end

  describe "finish step routing" do
    test "notifies dependents when a prompted step transitions into finish" do
      %{user: user, project: project, task: task} = setup_linear_workflow(step_count: 2)
      dependent_workflow = create_workflow(user, project, name: "Dependent Workflow")
      dependent_step = create_step(user, dependent_workflow, %{name: "dependent_step"})

      {:ok, _} =
        Accounts.Workflows.update(dependent_workflow, %{initial_step_id: dependent_step.id})

      dependent = create_task(user, project) |> assign_workflow_to_task(dependent_workflow)
      {:ok, _dependency} = TaskDependencies.add_dependency(dependent, task)

      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)
      simulate_daemon_completion(task.id, project.id)
      await_exit(pid)

      assert [{dependent_pid, _}] =
               Registry.lookup(Sacrum.Orchestrator.TaskRegistry, dependent.id)

      Process.exit(dependent_pid, :shutdown)
    end

    test "routes to finish and completes without dispatching the destination" do
      %{user: user, project: project, steps: [s1, _s2, s3], task: task} =
        setup_linear_workflow(step_count: 3)

      pid = start_orchestrator!(task, user)

      await_dispatch(task, pid)
      assert reload_task(task).current_step_id == s1.id
      simulate_daemon_completion(task.id, project.id, "s1 done")

      await_dispatch(task, pid)
      simulate_daemon_completion(task.id, project.id, "s2 done")
      await_exit(pid)

      completed = reload_task(task)
      assert completed.current_step_id == s3.id
      assert completed.completed_at != nil

      executions = get_all_executions(task.id)
      assert Enum.map(executions, & &1.step_name) == ["step_1", "step_2"]
      assert Enum.all?(executions, &(&1.status == "completed"))
    end

    test "wait_children with no children advances and dispatches the final step when prompted" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step =
        create_step(user, workflow, %{
          name: "wait_step",
          step_order: 1,
          step_type: "wait_children"
        })

      final_step =
        create_step(user, workflow, %{name: "final_step", step_order: 2, step_type: "finish"})

      create_transition(user, wait_step, final_step)
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent w/ wait_children"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      pid = start_orchestrator!(parent_task, user)

      await_exit(pid)

      completed = reload_task(parent_task)
      assert completed.current_step_id == final_step.id
      assert completed.completed_at != nil

      refute Enum.any?(get_all_executions(parent_task.id), &(&1.step_id == final_step.id))
    end
  end

  describe "stop step routing" do
    defp setup_stop_boundary_workflow do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      work_step =
        create_step(user, workflow, %{
          name: "work_step",
          step_order: 1,
          step_type: "llm_inference",
          config: %{"prompt" => "Do the work"}
        })

      stop_step =
        create_step(user, workflow, %{name: "stop_boundary", step_order: 2, step_type: "stop"})

      loop_start =
        create_step(user, workflow, %{
          name: "loop_start",
          step_order: 3,
          step_type: "llm_inference",
          config: %{"prompt" => "Start the next iteration"}
        })

      create_transition(user, work_step, stop_step)
      create_transition(user, stop_step, loop_start)
      create_transition(user, loop_start, stop_step)
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: work_step.id})

      task = create_task(user, project)
      task = assign_workflow_to_task(task, workflow)

      %{user: user, project: project, task: task, work_step: work_step, stop_step: stop_step}
    end

    test "ends the current run at stop without dispatching or completing the task" do
      %{user: user, project: project, task: task, stop_step: stop_step} =
        setup_stop_boundary_workflow()

      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)
      simulate_daemon_completion(task.id, project.id, "work complete")
      await_exit(pid)

      task = reload_task(task)
      task_run = latest_task_run(task.id)

      assert task.current_step_id == stop_step.id
      assert task.completed_at == nil
      assert task_run.status == :stopped
      assert task_run.outcome_kind == "run_boundary"
      assert task_run.outcome_context["reason"] == "stop_step"
      assert task_run.outcome_context["step_id"] == stop_step.id
      assert %DateTime{} = task_run.ended_at
      assert {:error, :not_found} = Accounts.TaskRuns.get_active_for_task(user.id, task.id)

      assert [%StepExecution{step_name: "work_step", status: "completed"}] =
               get_all_executions(task.id)
    end

    test "a new TaskRun bypasses stop and executes the destination in that run" do
      %{user: user, project: project, task: task, stop_step: stop_step} =
        setup_stop_boundary_workflow()

      first_pid = start_orchestrator!(task, user)
      await_dispatch(task, first_pid)
      simulate_daemon_completion(task.id, project.id, "first iteration")
      await_exit(first_pid)

      first_run = latest_task_run(task.id)
      assert first_run.status == :stopped

      second_pid = start_orchestrator!(task, user)
      await_dispatch(task, second_pid)

      second_run = latest_task_run(task.id)
      assert second_run.id != first_run.id
      assert reload_task(task).current_step_id != stop_step.id

      second_execution = get_latest_started_execution(task.id)
      assert second_execution.task_run_id == second_run.id
      assert second_execution.step_name == "loop_start"

      simulate_daemon_completion(task.id, project.id, "second iteration")
      await_exit(second_pid)

      final_run = latest_task_run(task.id)
      assert final_run.id == second_run.id
      assert final_run.status == :stopped
      assert final_run.outcome_kind == "run_boundary"
      refute reload_task(task).completed_at
    end
  end

  describe "non-prompted continuation workflow" do
    test "continues into a promptless execute step instead of stopping" do
      %{user: user, project: project, steps: [_s1, s2, _s3], task: task} =
        setup_linear_workflow(step_count: 3, promptless_after_first: true)

      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)

      simulate_daemon_completion(task.id, project.id)
      await_dispatch(task, pid)
      assert reload_task(task).current_step_id == s2.id

      assert reload_task(task).completed_at == nil
    end

    test "completes at a promptless final sink step in a final workflow without executing it" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      active_step =
        create_step(user, workflow, %{
          name: "active_step",
          step_order: 1,
          config: %{"prompt" => "Run active step"}
        })

      sink_step =
        create_step(user, workflow, %{name: "done_sink", step_order: 2, step_type: "finish"})

      create_transition(user, active_step, sink_step)
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: active_step.id})

      task = create_task(user, project) |> assign_workflow_to_task(workflow)

      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)
      simulate_daemon_completion(task.id, project.id)
      await_exit(pid)

      task = reload_task(task)
      assert task.current_step_id == sink_step.id
      assert task.completed_at != nil

      executions = get_all_executions(task.id)
      assert Enum.any?(executions, &(&1.step_id == active_step.id))
      refute Enum.any?(executions, &(&1.step_id == sink_step.id))
    end
  end

  describe "PubSub filtering" do
    test "ignores status changes for other execution IDs" do
      %{user: user, project: project, task: task} =
        setup_linear_workflow(step_count: 1, finish_last_step: false)

      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)

      # Send a completion for a different execution ID
      Sacrum.Orchestrator.ExecutionEvents.broadcast_status_changed(
        Ecto.UUID.generate(),
        "completed"
      )

      # FSM should still be in :executing (it ignored the message)
      assert {:executing, _} = :sys.get_state(pid)

      # Now send the real completion
      simulate_daemon_completion(task.id, project.id)
      await_exit(pid)
    end
  end

  describe "configured workflow validation at TaskRun entry" do
    test "executes a configured route locally before it can acquire a daemon slot" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      source =
        create_step(user, workflow, %{
          name: "source",
          step_order: 1,
          config: %{"output_schema" => predecessor_schema(["approved"])}
        })

      destination =
        create_step(user, workflow, %{name: "finish", step_order: 3, step_type: "finish"})

      route =
        create_step(user, workflow, %{
          name: "configured route",
          step_order: 2,
          step_type: "route",
          config: %{"route_config" => intra_route_config(destination.id)}
        })

      create_transition(user, source, route)
      create_transition(user, route, destination)

      {:ok, _workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})

      task = create_task(user, project) |> assign_workflow_to_task(workflow)
      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)

      simulate_daemon_completion(
        task.id,
        project.id,
        Jason.encode!(%{"route" => %{"result" => "approved", "handoff" => %{}}})
      )

      await_exit(pid)

      assert reload_task(task).current_step_id == destination.id
      assert latest_task_run(task.id).status == :completed

      assert [source_execution, route_execution] = get_all_executions(task.id)
      assert source_execution.step_id == source.id
      assert source_execution.status == "completed"

      assert %StepExecution{
               id: route_execution_id,
               step_id: route_step_id,
               status: "completed",
               task_run_id: route_run_id,
               handoff: nil,
               context: %{
                 "route" => %{
                   "mode" => "deterministic",
                   "source_execution_id" => source_execution_id,
                   "config_version" => 1,
                   "matched_rule_id" => "approved",
                   "used_default" => false,
                   "context" => %{
                     "execution" => %{"step_visit_count" => 1},
                     "previous_output" => %{
                       "route" => %{"result" => "approved"}
                     }
                   }
                 }
               }
             } = route_execution

      assert source_execution_id == source_execution.id
      assert route_step_id == route.id
      assert route_run_id == latest_task_run(task.id).id
      assert latest_task_run(task.id).latest_step_execution_id == route_execution_id

      refute Map.has_key?(
               ExecutionPool.pool_status().in_use_by_scope,
               latest_task_run(task.id).id
             )
    end

    test "resumes after a deterministic intra-workflow route to an executable step" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      source =
        create_step(user, workflow, %{
          name: "source",
          step_order: 1,
          config: %{"output_schema" => predecessor_schema(["approved"])}
        })

      destination =
        create_step(user, workflow, %{
          name: "destination",
          step_order: 3,
          step_type: "llm_inference"
        })

      finish =
        create_step(user, workflow, %{name: "finish", step_order: 4, step_type: "finish"})

      route =
        create_step(user, workflow, %{
          name: "configured route",
          step_order: 2,
          step_type: "route",
          config: %{"route_config" => intra_route_config(destination.id)}
        })

      create_transition(user, source, route)
      create_transition(user, route, destination)
      create_transition(user, destination, finish)

      {:ok, _workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})

      task = create_task(user, project) |> assign_workflow_to_task(workflow)
      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)

      simulate_daemon_completion(
        task.id,
        project.id,
        Jason.encode!(%{"route" => %{"result" => "approved", "handoff" => %{}}})
      )

      await_dispatch(task, pid)

      assert %{current_step_id: destination_id} = reload_task(task)

      assert %StepExecution{status: "started", step_id: ^destination_id} =
               Enum.find(get_all_executions(task.id), &(&1.step_id == destination.id))

      simulate_daemon_completion(task.id, project.id, "destination complete")
      await_exit(pid)

      assert %{current_step_id: finish_id} = reload_task(task)
      assert finish_id == finish.id
      assert latest_task_run(task.id).status == :completed
    end

    test "resumes after a deterministic inter-workflow route to an executable step" do
      user = create_user()
      project = create_project(user)
      source_workflow = create_workflow(user, project, name: "Source Workflow")
      destination_workflow = create_workflow(user, project, name: "Destination Workflow")

      source =
        create_step(user, source_workflow, %{
          name: "source",
          step_order: 1,
          config: %{"output_schema" => predecessor_schema(["approved"])}
        })

      destination =
        create_step(user, destination_workflow, %{
          name: "destination",
          step_order: 1,
          step_type: "llm_inference"
        })

      finish =
        create_step(user, destination_workflow, %{
          name: "finish",
          step_order: 2,
          step_type: "finish"
        })

      create_transition(user, destination, finish)

      {:ok, _workflow_transition} =
        Accounts.WorkflowTransitions.insert(user.id, %{
          from_workflow_id: source_workflow.id,
          to_workflow_id: destination_workflow.id,
          project_id: project.id,
          target_step_id: destination.id
        })

      route =
        create_step(user, source_workflow, %{
          name: "configured route",
          step_order: 2,
          step_type: "route",
          config: %{"route_config" => inter_route_config(destination_workflow.id)}
        })

      create_transition(user, source, route)

      {:ok, _workflow} = Accounts.Workflows.update(source_workflow, %{initial_step_id: source.id})

      {:ok, _workflow} =
        Accounts.Workflows.update(destination_workflow, %{initial_step_id: destination.id})

      task = create_task(user, project) |> assign_workflow_to_task(source_workflow)
      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)

      simulate_daemon_completion(
        task.id,
        project.id,
        Jason.encode!(%{"route" => %{"result" => "approved", "handoff" => %{}}})
      )

      await_dispatch(task, pid)

      assert %{workflow_id: destination_workflow_id, current_step_id: destination_id} =
               reload_task(task)

      assert destination_workflow_id == destination_workflow.id

      assert %StepExecution{status: "started", step_id: ^destination_id} =
               Enum.find(get_all_executions(task.id), &(&1.step_id == destination.id))

      simulate_daemon_completion(task.id, project.id, "destination complete")
      await_exit(pid)

      assert %{current_step_id: finish_id} = reload_task(task)
      assert finish_id == finish.id
      assert latest_task_run(task.id).status == :completed
    end

    test "fails a drifted invalid graph before slot allocation or step execution" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      source =
        create_step(user, workflow, %{
          name: "source",
          step_order: 1,
          config: %{"output_schema" => predecessor_schema(["approved"])}
        })

      destination =
        create_step(user, workflow, %{name: "destination", step_order: 2, step_type: "finish"})

      route =
        create_step(user, workflow, %{
          name: "route",
          step_order: 3,
          step_type: "route",
          config: %{"route_config" => intra_route_config(destination.id)}
        })

      create_transition(user, source, route)
      outgoing = create_transition(user, route, destination)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})

      task = create_task(user, project)
      task = assign_workflow_to_task(task, workflow)
      assert task.current_step_id == source.id

      Repo.delete(outgoing)

      pid = start_orchestrator!(task, user)
      await_exit(pid)

      task_run = latest_task_run(task.id)
      assert task_run.status == :failed
      assert reload_task(task).current_step_id == source.id
      assert get_all_executions(task.id) == []
      refute Map.has_key?(ExecutionPool.pool_status().in_use_by_scope, task_run.id)
    end
  end

  describe "execution failure retry" do
    test "without a durable run a failure terminates immediately" do
      data = %FSMData{user_id: nil, project_id: nil, task: %{}}

      assert Retry.decision("failed", data) == {:retry_stopped, nil}
    end

    test "duplicate failure notifications leave the retry timer in place without warnings" do
      payload = %{id: "failed-execution", status: "failed"}
      data = %{task: %{id: "task"}, current_execution_id: payload.id}

      logs =
        capture_log([level: :warning], fn ->
          for message <- [
                {:step_execution_status_changed, payload},
                %Phoenix.Socket.Broadcast{
                  event: "step_execution_status_changed",
                  payload: payload
                }
              ] do
            assert :keep_state_and_data ==
                     TaskOrchestrator.handle_event(
                       :info,
                       message,
                       :retry_backoff,
                       data
                     )
          end
        end)

      refute logs =~ "Unhandled event"
    end

    test "failure log line includes the attempt counter" do
      %{user: user, project: project, task: task} =
        setup_linear_workflow(step_count: 1, finish_last_step: false)

      pid = start_orchestrator!(task, user)
      await_dispatch(task, pid)

      logs =
        capture_log([level: :error], fn ->
          simulate_daemon_failure(task.id, project.id)
          await_dispatch(task, pid)
          assert length(get_all_executions(task.id)) == 2
        end)

      assert logs =~ "attempt=1/5"
    end
  end

  describe "wait_children step type" do
    defp create_wait_children_step(user, workflow, attrs \\ %{}) do
      create_step(
        user,
        workflow,
        Map.merge(
          %{
            name: "wait_children",
            step_order: 1,
            step_type: "wait_children"
          },
          attrs
        )
      )
    end

    defp create_child_task(user, project, parent_task) do
      task = create_task(user, project, %{title: "Child Task"})

      {:ok, task} = Accounts.Tasks.update(task, %{parent_id: parent_task.id})

      {:ok, task} =
        Accounts.Tasks.update(task, %{
          workspace: %{
            daemon_id: Sacrum.Repo.Schemas.Task.workspace_daemon(parent_task),
            worktree_path: Sacrum.Repo.Schemas.Task.workspace_worktree(task)
          }
        })

      task
    end

    defp create_child_workflow(user, project) do
      child_workflow = create_workflow(user, project)
      child_step = create_step(user, child_workflow, %{name: "child_step", step_order: 1})
      {:ok, _} = Accounts.Workflows.update(child_workflow, %{initial_step_id: child_step.id})
      child_workflow
    end

    defp create_completed_child_task(user, project, parent_task) do
      child_task =
        user
        |> create_child_task(project, parent_task)
        |> assign_workflow_to_task(create_child_workflow(user, project))

      {:ok, child_task} =
        Repo.update(Ecto.Changeset.change(child_task, %{completed_at: DateTime.utc_now()}))

      child_task
    end

    defp wait_children_executions(task_id) do
      Repo.all(
        from(e in StepExecution,
          where: e.task_id == ^task_id and e.step_type == :wait_children,
          order_by: [asc: e.inserted_at]
        )
      )
    end

    defp setup_wait_children_parent(wait_step_attrs \\ %{}) do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step = create_wait_children_step(user, workflow, wait_step_attrs)

      final_step =
        create_step(user, workflow, %{name: "final_step", step_order: 2, step_type: "finish"})

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      %{
        user: user,
        project: project,
        workflow: workflow,
        wait_step: wait_step,
        final_step: final_step,
        parent_task: parent_task
      }
    end

    test "on entry to wait_children, schedules all children and creates waiting execution" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      # Create wait_children step
      wait_step = create_wait_children_step(user, workflow)

      final_step =
        create_step(user, workflow, %{name: "final_step", step_order: 2, step_type: "finish"})

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      # Create parent task with children
      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      # Create children with workflows
      child_workflow_1 = create_workflow(user, project)

      child_step_1 =
        create_step(user, child_workflow_1, %{
          name: "child_step_1",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow_1, %{initial_step_id: child_step_1.id})

      child_task_1 = create_child_task(user, project, parent_task)
      child_task_1 = assign_workflow_to_task(child_task_1, child_workflow_1)

      child_workflow_2 = create_workflow(user, project)

      child_step_2 =
        create_step(user, child_workflow_2, %{
          name: "child_step_2",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow_2, %{initial_step_id: child_step_2.id})

      child_task_2 = create_child_task(user, project, parent_task)
      child_task_2 = assign_workflow_to_task(child_task_2, child_workflow_2)

      # Start parent orchestrator
      pid = start_orchestrator!(parent_task, user)

      # Parent should enter wait_children and then exit
      await_exit(pid)

      # Verify waiting execution was created with child IDs
      waiting_executions =
        Repo.all(
          from(e in StepExecution,
            where: e.task_id == ^parent_task.id and e.status == "waiting"
          )
        )

      assert length(waiting_executions) == 1
      waiting_exec = hd(waiting_executions)
      assert waiting_exec.handoff != nil
      assert waiting_exec.handoff["child_ids"] != nil
      child_ids = waiting_exec.handoff["child_ids"]
      assert Enum.member?(child_ids, child_task_1.id)
      assert Enum.member?(child_ids, child_task_2.id)
      assert waiting_exec.task_run_id != nil

      {:ok, parent_run} = Accounts.TaskRuns.get_active_for_task(user.id, parent_task.id)
      assert parent_run.id == waiting_exec.task_run_id
      assert parent_run.status == :waiting
      assert parent_run.latest_step_execution_id == waiting_exec.id

      # Clean up spawned child orchestrators
      cleanup_spawned_orchestrators([child_task_1.id, child_task_2.id])
    end

    test "parent orchestrator exits after entering wait_children (no process in TaskRegistry)" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step = create_wait_children_step(user, workflow)

      final_step =
        create_step(user, workflow, %{name: "final_step", step_order: 2, step_type: "finish"})

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      child_workflow = create_workflow(user, project)

      child_step =
        create_step(user, child_workflow, %{
          name: "child_step",
          step_order: 1,
          step_type: "human_input"
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow, %{initial_step_id: child_step.id})

      child_task = create_child_task(user, project, parent_task)
      child_task = assign_workflow_to_task(child_task, child_workflow)

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      # Verify no orchestrator is registered for parent
      refute GenServer.whereis(
               {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, parent_task.id}}
             )

      # Clean up spawned child orchestrator
      cleanup_spawned_orchestrators([child_task.id])
    end

    test "when non-last child reaches done, no parent orchestrator starts" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step = create_wait_children_step(user, workflow)

      final_step =
        create_step(user, workflow, %{name: "final_step", step_order: 2, step_type: "finish"})

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      # Create two children
      child_workflow_1 = create_workflow(user, project)

      child_step_1 =
        create_step(user, child_workflow_1, %{
          name: "child_step_1",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow_1, %{initial_step_id: child_step_1.id})

      child_task_1 = create_child_task(user, project, parent_task)
      child_task_1 = assign_workflow_to_task(child_task_1, child_workflow_1)

      child_workflow_2 = create_workflow(user, project)

      child_step_2 =
        create_step(user, child_workflow_2, %{
          name: "child_step_2",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow_2, %{initial_step_id: child_step_2.id})

      child_task_2 = create_child_task(user, project, parent_task)
      child_task_2 = assign_workflow_to_task(child_task_2, child_workflow_2)

      # Start parent and let it enter wait_children
      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      # Complete first child (via marking it as done)
      {:ok, _} =
        Repo.update(Ecto.Changeset.change(child_task_1, %{completed_at: DateTime.utc_now()}))

      # Notify scheduler of first child completion
      Sacrum.Orchestrator.Scheduler.notify_task_completed(child_task_1.id, %{status: "completed"})

      # Parent should NOT have an orchestrator running
      refute GenServer.whereis(
               {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, parent_task.id}}
             )

      # Clean up spawned child orchestrators
      cleanup_spawned_orchestrators([child_task_1.id, child_task_2.id])
    end

    test "when last child reaches done, parent orchestrator resumes and advances" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step = create_wait_children_step(user, workflow)

      final_step =
        create_step(user, workflow, %{
          name: "final_step",
          step_order: 2,
          step_type: "finish"
        })

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      # Create single child
      child_workflow = create_workflow(user, project)

      child_step =
        create_step(user, child_workflow, %{
          name: "child_step",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow, %{initial_step_id: child_step.id})

      child_task = create_child_task(user, project, parent_task)
      child_task = assign_workflow_to_task(child_task, child_workflow)

      # Start parent
      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      # Verify waiting execution exists
      waiting_execs =
        Repo.all(
          from(e in StepExecution,
            where: e.task_id == ^parent_task.id and e.status == "waiting"
          )
        )

      assert length(waiting_execs) == 1

      # Complete the child
      {:ok, _} =
        Repo.update(Ecto.Changeset.change(child_task, %{completed_at: DateTime.utc_now()}))

      # Notify scheduler
      Sacrum.Orchestrator.Scheduler.notify_task_completed(child_task.id, %{status: "completed"})

      await_registered_exit(parent_task)

      # Parent should transition to final_step
      parent_task = Repo.get(Sacrum.Repo.Schemas.Task, parent_task.id)
      assert parent_task.current_step_id == final_step.id

      # Clean up any remaining orchestrators
      cleanup_spawned_orchestrators([child_task.id, parent_task.id])
    end

    test "parent waits for an unfinished review child and wakes on task completion" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step = create_wait_children_step(user, workflow)

      final_step =
        create_step(user, workflow, %{
          name: "final_step",
          step_type: "finish",
          step_order: 2
        })

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      # Create child with waiting execution (parked in Human Review)
      child_workflow = create_workflow(user, project)

      child_step =
        create_step(user, child_workflow, %{
          name: "Review",
          step_type: "human_input",
          config: %{question: "Continue?"},
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow, %{initial_step_id: child_step.id})

      child_task = create_child_task(user, project, parent_task)
      child_task = assign_workflow_to_task(child_task, child_workflow)

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)
      await_registered_exit(child_task)
      child_run = latest_task_run(child_task.id)
      assert child_run.status == :waiting

      assert Repo.get!(StepExecution, child_run.latest_step_execution_id).step_type ==
               :human_input

      assert :no_wake == WaitChildren.should_wake_parent(parent_task)

      # A stale review cursor cannot override the recorded task completion.
      Repo.update!(Ecto.Changeset.change(child_task, %{completed_at: DateTime.utc_now()}))
      assert :wake == WaitChildren.should_wake_parent(parent_task)
      Sacrum.Orchestrator.Scheduler.notify_task_completed(child_task.id, %{status: "completed"})
      await_registered_exit(parent_task)
      assert reload_task(parent_task).current_step_id == final_step.id

      # Clean up spawned child orchestrator
      cleanup_spawned_orchestrators([child_task.id])
    end

    test "works recursively with two levels: parent > child" do
      user = create_user()
      project = create_project(user)

      # Create parent workflow with wait_children
      parent_workflow = create_workflow(user, project)
      parent_wait_step = create_wait_children_step(user, parent_workflow)

      parent_final_step =
        create_step(user, parent_workflow, %{
          name: "parent_final",
          step_order: 2
        })

      create_transition(user, parent_wait_step, parent_final_step)

      {:ok, _} =
        Accounts.Workflows.update(parent_workflow, %{initial_step_id: parent_wait_step.id})

      # Create parent
      parent_task = create_task(user, project, %{title: "Parent"})
      parent_task = assign_workflow_to_task(parent_task, parent_workflow)

      {:ok, root_task_run} =
        Accounts.TaskRuns.insert(user.id, project.id, parent_task.id, %{
          status: :queued,
          max_concurrency: 1
        })

      # Create child workflow with wait_children
      child_workflow = create_workflow(user, project)
      child_wait_step = create_wait_children_step(user, child_workflow)

      child_final_step =
        create_step(user, child_workflow, %{
          name: "child_final",
          step_order: 2
        })

      create_transition(user, child_wait_step, child_final_step)

      {:ok, _} =
        Accounts.Workflows.update(child_workflow, %{initial_step_id: child_wait_step.id})

      # Create child as child of parent
      child_task = create_child_task(user, project, parent_task)
      child_task = assign_workflow_to_task(child_task, child_workflow)

      # Create grandchild workflow (leaf)
      leaf_workflow = create_workflow(user, project)

      leaf_step =
        create_step(user, leaf_workflow, %{
          name: "leaf_step",
          step_order: 1
        })

      leaf_finish =
        create_step(user, leaf_workflow, %{name: "finish", step_order: 2, step_type: "finish"})

      create_transition(user, leaf_step, leaf_finish)

      child_finish =
        create_step(user, child_workflow, %{name: "finish", step_order: 3, step_type: "finish"})

      create_transition(user, child_final_step, child_finish)

      {:ok, _} = Accounts.Workflows.update(leaf_workflow, %{initial_step_id: leaf_step.id})

      # Create leaf as child of child
      leaf_task = create_child_task(user, project, child_task)
      leaf_task = assign_workflow_to_task(leaf_task, leaf_workflow)

      parent_pid = start_orchestrator!(parent_task, user)
      await_exit(parent_pid)

      # Both the parent and the middle child should have persisted waiting
      # StepExecutions and exited their orchestrator processes. The leaf's
      # prompted workflow has no wait_children step, so it runs to completion.
      parent_waiting =
        Repo.all(
          from(e in StepExecution,
            where: e.task_id == ^parent_task.id and e.status == "waiting"
          )
        )

      assert length(parent_waiting) == 1, "Parent should have a single waiting execution"
      parent_waiting_exec = hd(parent_waiting)

      await_registered_exit(child_task)

      child_waiting_exec =
        Repo.one!(
          from(e in StepExecution,
            where: e.task_id == ^child_task.id and e.status == "waiting",
            order_by: [desc: e.inserted_at],
            limit: 1
          )
        )

      parent_run = latest_task_run(parent_task.id)
      child_run = latest_task_run(child_task.id)
      leaf_run = latest_task_run(leaf_task.id)

      assert parent_run.parent_task_run_id == nil
      assert parent_run.root_task_run_id == nil
      assert parent_run.triggered_by_step_execution_id == nil
      assert parent_run.id == root_task_run.id
      assert parent_run.max_concurrency == 1

      assert child_run.parent_task_run_id == parent_run.id
      assert child_run.root_task_run_id == parent_run.id
      assert child_run.triggered_by_step_execution_id == parent_waiting_exec.id
      assert child_run.max_concurrency == nil

      assert leaf_run.parent_task_run_id == child_run.id
      assert leaf_run.root_task_run_id == parent_run.id
      assert leaf_run.triggered_by_step_execution_id == child_waiting_exec.id
      assert leaf_run.max_concurrency == nil

      assert {:ok, %{id: parent_root_id, max_concurrency: 1}} =
               Accounts.TaskRuns.get_concurrency_scope(child_run)

      assert parent_root_id == parent_run.id

      assert {:ok, %{id: ^parent_root_id, max_concurrency: 1}} =
               Accounts.TaskRuns.get_concurrency_scope(leaf_run)

      refute GenServer.whereis(
               {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, parent_task.id}}
             ),
             "Parent orchestrator must exit (pause lives in DB)"

      refute GenServer.whereis(
               {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, child_task.id}}
             ),
             "Middle child orchestrator must exit (pause lives in DB)"

      [{leaf_pid, _}] = Registry.lookup(Sacrum.Orchestrator.TaskRegistry, leaf_task.id)
      await_dispatch(leaf_task, leaf_pid)
      simulate_daemon_completion(leaf_task.id, project.id)
      await_exit(leaf_pid)

      [{child_pid, _}] = Registry.lookup(Sacrum.Orchestrator.TaskRegistry, child_task.id)
      await_dispatch(child_task, child_pid)
      assert reload_task(child_task).current_step_id == child_final_step.id
      simulate_daemon_completion(child_task.id, project.id)
      await_exit(child_pid)

      [{parent_pid, _}] = Registry.lookup(Sacrum.Orchestrator.TaskRegistry, parent_task.id)
      await_dispatch(parent_task, parent_pid)
      assert reload_task(parent_task).current_step_id == parent_final_step.id

      cleanup_spawned_orchestrators([leaf_task.id, child_task.id, parent_task.id])
    end

    test "no duplicate parent orchestrator when one already registered" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step = create_wait_children_step(user, workflow)

      final_step =
        create_step(user, workflow, %{
          name: "final_step",
          step_order: 2
        })

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      child_workflow = create_workflow(user, project)

      child_step =
        create_step(user, child_workflow, %{
          name: "child_step",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow, %{initial_step_id: child_step.id})

      child_task = create_child_task(user, project, parent_task)
      child_task = assign_workflow_to_task(child_task, child_workflow)

      # Start parent
      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      # Try to wake parent while trying to start another one simultaneously
      {:ok, _} =
        Repo.update(Ecto.Changeset.change(child_task, %{completed_at: DateTime.utc_now()}))

      # Start a new orchestrator for parent (simulating race condition)
      parent_pid = start_orchestrator!(parent_task, user)
      await_dispatch(parent_task, parent_pid)

      assert :ok =
               Sacrum.Orchestrator.Scheduler.notify_task_completed(child_task.id, %{
                 status: "completed"
               })

      assert [{^parent_pid, _}] =
               Registry.lookup(Sacrum.Orchestrator.TaskRegistry, parent_task.id)

      # Clean up spawned child orchestrator and any parent processes
      cleanup_spawned_orchestrators([child_task.id])
    end

    test "satisfied wait_children transition marks waiting execution as completed" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      wait_step =
        create_wait_children_step(user, workflow, %{
          persistence_options: %{"artifact" => %{"logical_name" => "children_result"}},
          config: %{"output_schema" => %{"type" => "object"}}
        })

      final_step =
        create_step(user, workflow, %{name: "final_step", step_order: 2, step_type: "finish"})

      create_transition(user, wait_step, final_step)

      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: wait_step.id})

      parent_task = create_task(user, project, %{title: "Parent Task"})
      parent_task = assign_workflow_to_task(parent_task, workflow)

      child_workflow_1 = create_workflow(user, project)

      child_step_1 =
        create_step(user, child_workflow_1, %{
          name: "child_step_1",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow_1, %{initial_step_id: child_step_1.id})

      child_task_1 = create_child_task(user, project, parent_task)
      child_task_1 = assign_workflow_to_task(child_task_1, child_workflow_1)

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      waiting_executions =
        Repo.all(
          from(e in StepExecution,
            where: e.task_id == ^parent_task.id and e.status == "waiting"
          )
        )

      assert length(waiting_executions) == 1
      waiting_exec_id = hd(waiting_executions).id

      {:ok, _} =
        Repo.update(Ecto.Changeset.change(child_task_1, %{completed_at: DateTime.utc_now()}))

      Sacrum.Orchestrator.Scheduler.notify_task_completed(child_task_1.id, %{status: "completed"})
      await_registered_exit(parent_task)

      waiting_exec = Repo.get!(StepExecution, waiting_exec_id)
      assert waiting_exec.status == "completed"

      snapshot = Jason.decode!(waiting_exec.output)
      assert snapshot["snapshot_type"] == "wait_children_status"
      assert snapshot["counts"]["total_direct_children"] == 1
      assert snapshot["counts"]["direct_done"] == 1
      assert [%{"id" => child_id, "state" => "done"}] = snapshot["direct_children"]
      assert child_id == child_task_1.id

      parent_task = Repo.get!(Sacrum.Repo.Schemas.Task, parent_task.id)
      assert parent_task.current_step_id == final_step.id

      assert [
               %{
                 logical_name: "children_result",
                 filename: "children_result.json",
                 body: body,
                 producing_execution_id: ^waiting_exec_id
               }
             ] =
               Accounts.Artifacts.list_for_subject(user.id, project.id, "task", parent_task.id)

      assert Jason.decode!(body)["snapshot_type"] == "wait_children_status"

      # Per new architecture: final steps are not executed, so no execution is created
      # The task simply advances to the final step as the terminal state
      final_executions =
        Repo.all(
          from(e in StepExecution,
            where:
              e.task_id == ^parent_task.id and
                e.step_id == ^final_step.id
          )
        )

      assert length(final_executions) == 0

      cleanup_spawned_orchestrators([child_task_1.id])
    end

    test "wait_children entry with no children advances through outgoing transition without failing the run" do
      %{user: user, parent_task: parent_task, final_step: final_step} =
        setup_wait_children_parent()

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      reloaded_task = reload_task(parent_task)
      assert reloaded_task.current_step_id == final_step.id

      task_run = latest_task_run(parent_task.id)
      refute task_run.status == :failed
      assert is_nil(task_run.outcome_kind) or task_run.outcome_kind != :orchestrator_failed
    end

    test "wait_children entry with no children leaves no waiting StepExecution" do
      %{user: user, parent_task: parent_task} = setup_wait_children_parent()

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      waiting_executions =
        Repo.all(
          from(e in StepExecution,
            where: e.task_id == ^parent_task.id and e.status == "waiting"
          )
        )

      assert waiting_executions == []

      completed_execution =
        Repo.one!(
          from(e in StepExecution,
            where:
              e.task_id == ^parent_task.id and
                e.step_type == :wait_children and
                e.status == "completed",
            limit: 1
          )
        )

      snapshot = Jason.decode!(completed_execution.output)
      assert snapshot["snapshot_type"] == "wait_children_status"
      assert snapshot["counts"]["total_direct_children"] == 0
      assert snapshot["direct_children"] == []
    end

    test "wait_children entry with all children already completed advances immediately" do
      %{user: user, project: project, parent_task: parent_task, final_step: final_step} =
        setup_wait_children_parent(%{
          persistence_options: %{"artifact" => %{"logical_name" => "children_result"}},
          config: %{"output_schema" => %{"type" => "object"}}
        })

      child_task = create_completed_child_task(user, project, parent_task)

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      assert reload_task(parent_task).current_step_id == final_step.id

      assert [%StepExecution{status: "completed"} = execution] =
               wait_children_executions(parent_task.id)

      assert execution.handoff["child_ids"] == []

      snapshot = Jason.decode!(execution.output)
      assert snapshot["direct_children"] == []
      assert snapshot["descendants"] == []

      assert [%{logical_name: "children_result", body: body}] =
               Accounts.Artifacts.list_for_subject(user.id, project.id, "task", parent_task.id)

      assert Jason.decode!(body) == snapshot

      assert Repo.all(from(tr in TaskRun, where: tr.task_id == ^child_task.id)) == []
    end

    test "direct restart of a satisfied parked run advances through a second wait" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      first = create_wait_children_step(user, workflow)
      second = create_wait_children_step(user, workflow, %{name: "second wait", step_order: 2})
      finish = create_step(user, workflow, %{name: "finish", step_type: "finish", step_order: 3})
      create_transition(user, first, second)
      create_transition(user, second, finish)
      {:ok, workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: first.id})
      parent = create_task(user, project) |> assign_workflow_to_task(workflow)
      child = create_child_task(user, project, parent) |> assign_workflow_to_task(workflow)
      {:ok, run} = Accounts.TaskRuns.insert(user.id, project.id, parent.id)

      data = %FSMData{
        user_id: user.id,
        project_id: project.id,
        task: parent,
        task_run_id: run.id,
        steps: %{first.id => first}
      }

      assert {:stop_parent, _, _} = WaitChildren.handle_wait_children_entry(data)
      assert Repo.reload!(run).status == :waiting
      Repo.update!(Ecto.Changeset.change(child, completed_at: DateTime.utc_now()))
      parent |> start_orchestrator!(user, task_run_id: run.id) |> await_exit()
      assert Repo.reload!(parent).current_step_id == finish.id
      assert Repo.reload!(run).status == :completed
    end

    test "restart after satisfied wait_children entry completes the recorded execution once" do
      %{
        user: user,
        project: project,
        parent_task: parent_task,
        final_step: final_step,
        wait_step: wait_step
      } =
        setup_wait_children_parent()

      child_task = create_completed_child_task(user, project, parent_task)
      parent_task = reload_task(parent_task)
      {:ok, task_run} = Accounts.TaskRuns.insert(user.id, project.id, parent_task.id)

      # Entry commits, then the orchestrator dies before the outgoing transition.
      data = %FSMData{
        user_id: user.id,
        project_id: project.id,
        task: parent_task,
        task_run_id: task_run.id,
        steps: %{wait_step.id => wait_step},
        transitions: %{},
        slot_id: nil
      }

      assert {:advance_parent, _, []} = WaitChildren.handle_wait_children_entry(data)

      assert [%StepExecution{id: execution_id, status: "waiting"}] =
               wait_children_executions(parent_task.id)

      pid = start_orchestrator!(parent_task, user, task_run_id: task_run.id)

      await_exit(pid)

      assert reload_task(parent_task).current_step_id == final_step.id

      assert [%StepExecution{id: ^execution_id, status: "completed"} = execution] =
               wait_children_executions(parent_task.id)

      assert execution.handoff["child_ids"] == []
      assert Repo.all(from(tr in TaskRun, where: tr.task_id == ^child_task.id)) == []
    end

    test "retry after a failed satisfied wait_children transition reuses the recorded execution" do
      %{
        user: user,
        project: project,
        parent_task: parent_task,
        wait_step: wait_step,
        final_step: final_step
      } =
        setup_wait_children_parent(%{
          persistence_options: %{"artifact" => %{"logical_name" => "children_result"}},
          config: %{"output_schema" => %{"type" => "object", "required" => ["missing"]}}
        })

      child_task = create_completed_child_task(user, project, parent_task)

      capture_log(fn ->
        pid = start_orchestrator!(parent_task, user)
        await_exit(pid)
      end)

      assert reload_task(parent_task).current_step_id == wait_step.id
      assert latest_task_run(parent_task.id).status == :failed

      assert [%StepExecution{id: execution_id, status: "waiting"}] =
               wait_children_executions(parent_task.id)

      {:ok, _} =
        Accounts.WorkflowSteps.update(wait_step, %{
          config: %{"output_schema" => %{"type" => "object"}}
        })

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      assert reload_task(parent_task).current_step_id == final_step.id

      assert [%StepExecution{id: ^execution_id, status: "completed"}] =
               wait_children_executions(parent_task.id)

      assert [%{logical_name: "children_result"}] =
               Accounts.Artifacts.list_for_subject(user.id, project.id, "task", parent_task.id)

      assert Repo.all(from(tr in TaskRun, where: tr.task_id == ^child_task.id)) == []
    end

    test "wait_children with completed and incomplete children wakes only after the rest complete" do
      %{user: user, project: project, parent_task: parent_task, wait_step: wait_step} =
        ctx = setup_wait_children_parent()

      completed_child = create_completed_child_task(user, project, parent_task)

      incomplete_child =
        user
        |> create_child_task(project, parent_task)
        |> assign_workflow_to_task(create_child_workflow(user, project))

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      assert reload_task(parent_task).current_step_id == wait_step.id

      assert [%StepExecution{id: execution_id, status: "waiting"} = execution] =
               wait_children_executions(parent_task.id)

      assert execution.handoff["child_ids"] == [incomplete_child.id]

      assert Repo.all(from(tr in TaskRun, where: tr.task_id == ^completed_child.id)) == []

      {:ok, _} =
        Repo.update(Ecto.Changeset.change(incomplete_child, %{completed_at: DateTime.utc_now()}))

      Sacrum.Orchestrator.Scheduler.notify_task_completed(incomplete_child.id, %{
        status: "completed"
      })

      await_registered_exit(parent_task)
      assert reload_task(parent_task).current_step_id == ctx.final_step.id

      assert [%StepExecution{id: ^execution_id, status: "completed"}] =
               wait_children_executions(parent_task.id)

      cleanup_spawned_orchestrators([incomplete_child.id, parent_task.id])
    end

    test "wait_children entry with one or more children still parks in waiting state" do
      %{user: user, project: project, parent_task: parent_task, wait_step: wait_step} =
        setup_wait_children_parent()

      child_workflow = create_workflow(user, project)

      child_step =
        create_step(user, child_workflow, %{
          name: "child_step",
          step_order: 1
        })

      {:ok, _} = Accounts.Workflows.update(child_workflow, %{initial_step_id: child_step.id})

      child_task = create_child_task(user, project, parent_task)
      child_task = assign_workflow_to_task(child_task, child_workflow)

      pid = start_orchestrator!(parent_task, user)
      await_exit(pid)

      waiting_executions =
        Repo.all(
          from(e in StepExecution,
            where: e.task_id == ^parent_task.id and e.status == "waiting"
          )
        )

      assert length(waiting_executions) == 1
      waiting_exec = hd(waiting_executions)
      assert waiting_exec.step_type == :wait_children
      assert waiting_exec.handoff["child_ids"] == [child_task.id]

      {:ok, parent_run} = Accounts.TaskRuns.get_active_for_task(user.id, parent_task.id)
      assert parent_run.status == :waiting
      assert parent_run.latest_step_execution_id == waiting_exec.id

      reloaded_parent = reload_task(parent_task)
      assert reloaded_parent.current_step_id == wait_step.id

      cleanup_spawned_orchestrators([child_task.id])
    end
  end
end
