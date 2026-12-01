defmodule Sacrum.Orchestrator.IntegrationTest do
  @moduledoc """
  End-to-end integration tests for the orchestrator post-`entered`-removal.

  These tests assert the full dispatch contract: the orchestrator creates a
  `started` StepExecution row and emits a `run_step` broadcast. Daemon completion
  is simulated by broadcasting `step_execution_status_changed`. They also cover
  stop-then-restart, where the in-flight execution must be marked `cancelled`
  and a fresh dispatch happen on the same step on restart.
  """

  use Sacrum.DataCase, async: false

  import Ecto.Query

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator
  alias Sacrum.Orchestrator.ExecutionPool
  alias Sacrum.Orchestrator.Routing.HumanInput
  alias Sacrum.Orchestrator.TaskFSMSupervisor
  alias Sacrum.Orchestrator.TaskOrchestrator
  alias Sacrum.Orchestrator.TaskRegistry
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias Sacrum.Orchestrator.Routing.HumanInput.Draft
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.HumanInput, as: HumanInputConfig

  # ===== Setup helpers =====

  @approval_schema %{
    "type" => "object",
    "properties" => %{"approved" => %{"type" => "boolean"}},
    "required" => ["approved"]
  }

  @review_schema %{
    "type" => "object",
    "properties" => %{
      "decision" => %{"type" => "string", "enum" => ["revise", "done"]},
      "notes" => %{"type" => "string"}
    },
    "required" => ["decision", "notes"]
  }

  @default_config %{
    "agents" => ["test"],
    "skills" => ["test_skill"],
    "agent_config" => %{"model" => "test-model"},
    "prompt" => "Run step for task {task_id}"
  }

  defp create_user do
    {:ok, user} =
      Repo.Users.insert(%{
        email: "integration_test@example.com",
        username: "integration_test",
        password: "password123"
      })

    user
  end

  defp create_project(user) do
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Integration Project"})
    project
  end

  defp create_workflow(user, project) do
    {:ok, workflow} =
      Accounts.Workflows.insert(user.id, project.id, %{
        name: "Integration Workflow"
      })

    workflow
  end

  defp create_step(user, workflow, attrs) do
    default_attrs = %{
      "name" => "step",
      "step_order" => 1,
      "workflow_id" => workflow.id,
      "project_id" => workflow.project_id
    }

    merged =
      default_attrs
      |> Map.merge(Map.new(attrs, fn {k, v} -> {to_string(k), v} end))
      |> put_default_config()

    {:ok, step} = Accounts.WorkflowSteps.insert(user.id, workflow_step_attrs(merged))
    step
  end

  # llm_inference steps get the default agent settings under any config the
  # caller supplies.
  defp put_default_config(attrs) do
    if to_string(attrs["step_type"] || "llm_inference") == "llm_inference",
      do: Map.update(attrs, "config", @default_config, &Map.merge(@default_config, &1)),
      else: attrs
  end

  defp create_transition(user, from_step, to_step) do
    {:ok, _} =
      Accounts.StepTransitions.insert(user.id, %{
        "from_step_id" => from_step.id,
        "to_step_id" => to_step.id,
        "project_id" => from_step.project_id,
        "label" => "next"
      })
  end

  defp create_task(user, project) do
    {:ok, task} =
      Accounts.Tasks.insert(user.id, project.id, %{
        title: "Integration Task",
        description: "test",
        level: "task",
        priority: "medium",
        tags: ["test"]
      })

    assign_workspace(task, user.id)
  end

  defp setup_linear_workflow(opts) do
    step_count = Keyword.get(opts, :step_count, 3)
    finish_last_step = Keyword.get(opts, :finish_last_step, true)
    first_prompt = Keyword.get(opts, :first_prompt, "Run step for task {task_id}")
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    steps =
      for i <- 1..step_count do
        if i == step_count and finish_last_step do
          create_step(user, workflow, %{name: "step_#{i}", step_order: i, step_type: "finish"})
        else
          create_step(user, workflow, %{
            name: "step_#{i}",
            step_order: i,
            config: %{"prompt" => first_prompt}
          })
        end
      end

    steps
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.each(fn [from, to] -> create_transition(user, from, to) end)

    [first_step | _] = steps
    {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: first_step.id})

    task = create_task(user, project)
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)

    %{user: user, project: project, workflow: workflow, steps: steps, task: task}
  end

  defp setup_human_input_workflow(opts) do
    next_final? = Keyword.get(opts, :next_final?, false)
    next_prompt = Keyword.get(opts, :next_prompt, "After human input")
    human_config = Keyword.get(opts, :human_config, %{})

    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    human_step =
      create_step(user, workflow, %{
        name: "human_input",
        step_order: 1,
        step_type: "human_input",
        config: human_config
      })

    next_step =
      if next_final? do
        create_step(user, workflow, %{
          name: "after_human_input",
          step_order: 2,
          step_type: "finish"
        })
      else
        create_step(user, workflow, %{
          name: "after_human_input",
          step_order: 2,
          config: %{"prompt" => next_prompt}
        })
      end

    create_transition(user, human_step, next_step)
    {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: human_step.id})

    task = create_task(user, project)
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)

    %{
      user: user,
      project: project,
      workflow: workflow,
      human_step: human_step,
      next_step: next_step,
      task: task
    }
  end

  defp setup_human_input_review_loop do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    human_step =
      create_step(user, workflow, %{
        name: "review",
        step_order: 1,
        step_type: "human_input",
        config: %{
          "question" => "Visit {{ execution.step_visit_count }}: {{ execution.handoff.notes }}",
          "artifact" => "resolution",
          "output_schema" => @review_schema
        }
      })

    finish_step =
      create_step(user, workflow, %{name: "done", step_order: 3, step_type: "finish"})

    route_step =
      create_step(user, workflow, %{
        name: "triage",
        step_order: 2,
        step_type: "route",
        config: %{
          "route_config" => %{
            "version" => 1,
            "match_policy" => "exactly_one",
            "rules" => [
              %{
                "id" => "revise",
                "when" => %{
                  "ref" => "previous_output.decision",
                  "op" => "eq",
                  "value" => "revise"
                },
                "transition" => %{"type" => "intra_workflow", "step_id" => human_step.id},
                "handoff" => %{"notes" => "{{ previous_output.notes }}"}
              }
            ],
            "default" => %{
              "transition" => %{"type" => "intra_workflow", "step_id" => finish_step.id}
            }
          }
        }
      })

    create_transition(user, human_step, route_step)
    create_transition(user, route_step, human_step)
    create_transition(user, route_step, finish_step)
    {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: human_step.id})

    task = create_task(user, project)
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)

    %{user: user, task: task, human_step: human_step}
  end

  defp setup_stop_boundary_workflow do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    work_step =
      create_step(user, workflow, %{
        name: "work",
        step_order: 1,
        step_type: "llm_inference",
        config: %{"prompt" => "Do one iteration"}
      })

    stop_step =
      create_step(user, workflow, %{name: "run_boundary", step_order: 2, step_type: "stop"})

    loop_step =
      create_step(user, workflow, %{
        name: "loop_start",
        step_order: 3,
        step_type: "llm_inference",
        config: %{"prompt" => "Continue the next iteration"}
      })

    create_transition(user, work_step, stop_step)
    create_transition(user, stop_step, loop_step)
    create_transition(user, loop_step, stop_step)
    {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: work_step.id})

    task = create_task(user, project)
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)

    %{
      user: user,
      project: project,
      workflow: workflow,
      work_step: work_step,
      stop_step: stop_step,
      loop_step: loop_step,
      task: task
    }
  end

  # ===== Orchestration helpers =====

  defp subscribe_daemon(task) do
    daemon_id = Sacrum.Repo.Schemas.Task.workspace_daemon(task)
    :ok = Phoenix.PubSub.subscribe(Sacrum.PubSub, "daemon:#{daemon_id}")
  end

  defp start_orchestrator(task, user, opts \\ []) do
    child_spec = {TaskOrchestrator, [task_id: task.id, user_id: user.id] ++ opts}
    {:ok, pid} = TaskFSMSupervisor.start_child(child_spec)
    ExUnit.Callbacks.on_exit(fn -> ensure_terminated(pid) end)
    pid
  end

  defp ensure_terminated(pid) do
    if Process.alive?(pid) do
      ref = Process.monitor(pid)
      _ = TaskFSMSupervisor.terminate_child(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        500 -> :ok
      end
    end
  end

  defp wait_for_state(pid, expected, timeout \\ 2000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_state(pid, expected, deadline)
  end

  defp do_wait_for_state(pid, expected, deadline) do
    cond do
      not Process.alive?(pid) ->
        if expected in [:completed, :failed],
          do: :ok,
          else: flunk("Process exited while waiting for #{inspect(expected)}")

      System.monotonic_time(:millisecond) > deadline ->
        {state, _} = :sys.get_state(pid)
        flunk("Timed out waiting for #{inspect(expected)}, FSM is in #{inspect(state)}")

      true ->
        case :sys.get_state(pid) do
          {^expected, _} ->
            :ok

          _ ->
            Process.sleep(10)
            do_wait_for_state(pid, expected, deadline)
        end
    end
  end

  defp wait_for_orchestrator(task_id, timeout \\ 2000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_orchestrator(task_id, deadline)
  end

  defp do_wait_for_orchestrator(task_id, deadline) do
    case Registry.lookup(TaskRegistry, task_id) do
      [{pid, _}] ->
        pid

      [] ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("Timed out waiting for orchestrator for task #{task_id}")
        end

        Process.sleep(10)
        do_wait_for_orchestrator(task_id, deadline)
    end
  end

  defp wait_for_registry_clear(task_id, timeout \\ 1000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn -> Registry.lookup(TaskRegistry, task_id) end)
    |> Enum.find(fn
      [] ->
        true

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("Timed out waiting for registry to clear for task #{task_id}")
        end

        Process.sleep(10)
        false
    end)

    :ok
  end

  defp wait_for_exit(pid, timeout \\ 2000) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      timeout -> flunk("Process did not exit in #{timeout}ms")
    end
  end

  defp simulate_daemon_completion(task_id, _project_id, output) do
    execution = latest_started_execution(task_id)

    {:ok, updated} =
      execution
      |> StepExecution.update_changeset(%{status: "completed", output: output})
      |> Repo.update()

    Sacrum.Orchestrator.ExecutionEvents.broadcast_status_changed(updated)

    updated
  end

  defp simulate_daemon_failure(task_id, _project_id) do
    execution = latest_started_execution(task_id)

    {:ok, updated} =
      execution
      |> StepExecution.update_changeset(%{status: "failed", output: "daemon error"})
      |> Repo.update()

    Sacrum.Orchestrator.ExecutionEvents.broadcast_status_changed(updated)

    updated
  end

  defp wait_for_execution_count(task_id, expected, timeout \\ 2000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_execution_count(task_id, expected, deadline)
  end

  defp wait_until(fun, description, timeout \\ 2000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, description, deadline)
  end

  defp wait_for_queue_length(expected, timeout \\ 2000) do
    wait_until(
      fn -> ExecutionPool.pool_status().queue_length == expected end,
      "execution pool queue length #{expected}",
      timeout
    )
  end

  defp do_wait_for_execution_count(task_id, expected, deadline) do
    actual = length(executions_for_task(task_id))

    cond do
      actual >= expected ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("Timed out waiting for #{expected} executions, have #{actual}")

      true ->
        Process.sleep(10)
        do_wait_for_execution_count(task_id, expected, deadline)
    end
  end

  defp do_wait_until(fun, description, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("Timed out waiting for #{description}")

      true ->
        Process.sleep(10)
        do_wait_until(fun, description, deadline)
    end
  end

  defp latest_started_execution(task_id) do
    Repo.one!(
      from(e in StepExecution,
        where: e.task_id == ^task_id and e.status == "started",
        order_by: [desc: e.inserted_at],
        limit: 1
      )
    )
  end

  defp executions_for_task(task_id) do
    Repo.all(
      from(e in StepExecution,
        where: e.task_id == ^task_id,
        order_by: [asc: e.inserted_at]
      )
    )
  end

  defp assert_run_step_for(execution_id, _step_name) do
    assert_receive %Phoenix.Socket.Broadcast{
                     event: "run_step",
                     payload: %{id: ^execution_id}
                   },
                   1500
  end

  defp drain_run_step_broadcasts do
    receive do
      %Phoenix.Socket.Broadcast{event: "run_step"} -> drain_run_step_broadcasts()
    after
      0 -> :ok
    end
  end

  # ===== Tests =====

  describe "fresh orchestration with no prior executions" do
    test "creates the first started execution and broadcasts run_step for the current step" do
      %{user: user, project: _project, steps: [s1 | _], task: task} =
        setup_linear_workflow(step_count: 3)

      assert executions_for_task(task.id) == []
      subscribe_daemon(task)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)

      executions = executions_for_task(task.id)

      assert [%StepExecution{step_id: step_id, step_name: "step_1", status: "started"} = exec] =
               executions

      assert step_id == s1.id

      assert_run_step_for(exec.id, "step_1")
    end
  end

  describe "human_input orchestration" do
    test "entering a human_input step parks the run without daemon dispatch" do
      %{user: user, project: _project, human_step: human_step, task: task} =
        setup_human_input_workflow(next_final?: true)

      in_use_before = ExecutionPool.pool_status().in_use_count
      subscribe_daemon(task)

      pid = start_orchestrator(task, user)
      wait_for_exit(pid)

      assert ExecutionPool.pool_status().in_use_count == in_use_before

      assert [
               %StepExecution{
                 step_id: step_id,
                 step_name: "human_input",
                 step_type: :human_input,
                 status: "waiting",
                 output: nil,
                 config: %HumanInputConfig{role: nil, question: nil, output_schema: nil}
               } = execution
             ] = executions_for_task(task.id)

      assert step_id == human_step.id

      task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
      assert task_run.status == :waiting
      assert task_run.latest_step_execution_id == execution.id

      refute_receive %Phoenix.Socket.Broadcast{event: "run_step"}, 100
    end

    test "valid human output completes the waiting execution and resumes the same TaskRun" do
      %{
        user: user,
        project: _project,
        next_step: next_step,
        task: task
      } =
        setup_human_input_workflow(next_prompt: "Received: {{ execution.previous_output }}")

      subscribe_daemon(task)

      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [waiting_execution] = executions_for_task(task.id)
      task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
      drain_run_step_broadcasts()

      assert {:ok, %StepExecution{id: resumed_id}} =
               HumanInput.resume(user.id, waiting_execution.id, %{approved: true})

      assert resumed_id == waiting_execution.id
      wait_for_execution_count(task.id, 2)

      [completed_human, next_execution] = executions_for_task(task.id)
      assert completed_human.id == waiting_execution.id
      assert completed_human.status == "completed"
      assert completed_human.output == ~s({"approved":true})
      assert Jason.decode!(completed_human.output) == %{"approved" => true}

      assert next_execution.step_id == next_step.id
      assert next_execution.status == "started"
      assert next_execution.task_run_id == task_run.id

      assert [same_run] = Repo.all(from(run in TaskRun, where: run.task_id == ^task.id))
      assert same_run.id == task_run.id
      assert same_run.status == :executing
      assert same_run.latest_step_execution_id == next_execution.id

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "run_step",
                       payload: %{id: next_execution_id, prompt: ~s(Received: {"approved":true})}
                     },
                     1500

      assert next_execution_id == next_execution.id

      assert {:ok, :stopped} = Orchestrator.stop(task.id)
      wait_for_registry_clear(task.id)
    end

    test "the waiting execution holds the rendered question, verbatim role, artifact, and output schema" do
      %{user: user, task: task} =
        setup_human_input_workflow(
          next_final?: true,
          human_config: %{
            "role" => "You help decide whether {{ task.title }} can ship.",
            "question" => "Approve {{ task.title }} (visit {{ execution.step_visit_count }})",
            "artifact" => "approval",
            "output_schema" => @approval_schema
          }
        )

      pid = start_orchestrator(task, user)
      wait_for_exit(pid)

      assert [%StepExecution{status: "waiting", config: config}] = executions_for_task(task.id)

      assert config == %HumanInputConfig{
               version: 2,
               role: "You help decide whether {{ task.title }} can ship.",
               question: "Approve #{task.title} (visit 1)",
               artifact: "approval",
               output_schema: @approval_schema
             }
    end

    test "the question renders an earlier step's output when the run parks" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      plan_schema = %{
        "type" => "object",
        "properties" => %{"open_question" => %{"type" => "string"}},
        "required" => ["open_question"],
        "additionalProperties" => false
      }

      plan =
        create_step(user, workflow, %{
          name: "plan",
          step_order: 1,
          config: %{"output_schema" => plan_schema}
        })

      gate =
        create_step(user, workflow, %{
          name: "gate",
          step_order: 2,
          step_type: "human_input",
          config: %{
            "role" => "You help a release manager decide.",
            "question" => "{{ steps.plan.output.open_question }}"
          }
        })

      create_transition(user, plan, gate)
      {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: plan.id})
      task = create_task(user, project)
      {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)
      simulate_daemon_completion(task.id, project.id, ~s({"open_question": "Ship v2?"}))
      wait_for_exit(pid)

      assert [_plan, %StepExecution{step_id: step_id, status: "waiting", config: config}] =
               executions_for_task(task.id)

      assert step_id == gate.id
      assert config.question == "Ship v2?"
      assert config.role == "You help a release manager decide."
    end

    test "a non-conforming response is rejected and the execution stays waiting" do
      %{user: user, task: task} =
        setup_human_input_workflow(
          next_final?: true,
          human_config: %{"output_schema" => @approval_schema}
        )

      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [waiting_execution] = executions_for_task(task.id)

      assert {:error, {:invalid_human_input, _reason}} =
               HumanInput.resume(user.id, waiting_execution.id, %{"approved" => "yes"})

      reloaded_execution = Repo.get!(StepExecution, waiting_execution.id)
      assert reloaded_execution.status == "waiting"
      assert reloaded_execution.output == nil

      task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
      assert task_run.status == :waiting
      assert task_run.latest_step_execution_id == waiting_execution.id
    end

    test "a route looping back to the gate renders its handoff and visit count" do
      %{user: user, task: task, human_step: human_step} = setup_human_input_review_loop()

      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [first_gate] = executions_for_task(task.id)
      assert first_gate.config.question == "Visit 1: "

      assert {:ok, _completed} =
               HumanInput.resume(user.id, first_gate.id, %{
                 "decision" => "revise",
                 "notes" => "tighten the scope"
               })

      wait_for_execution_count(task.id, 3)
      wait_for_registry_clear(task.id)

      assert [_first_gate, _route, second_gate] = executions_for_task(task.id)
      assert second_gate.step_id == human_step.id
      assert second_gate.status == "waiting"
      assert second_gate.handoff == %{"notes" => "tighten the scope"}
      assert second_gate.config.question == "Visit 2: tighten the scope"
    end

    test "resume from another user is rejected and leaves the run waiting" do
      %{user: user, task: task} = setup_human_input_workflow(next_final?: true)

      suffix = System.unique_integer([:positive])

      {:ok, other_user} =
        Repo.Users.insert(%{
          email: "human-input-other-#{suffix}@example.com",
          username: "human_input_other_#{suffix}",
          password: "password123"
        })

      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [waiting_execution] = executions_for_task(task.id)

      assert {:error, :not_found} =
               HumanInput.resume(other_user.id, waiting_execution.id, %{"approved" => true})

      reloaded_execution = Repo.get!(StepExecution, waiting_execution.id)
      assert reloaded_execution.status == "waiting"
      assert reloaded_execution.output == nil

      task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
      assert task_run.status == :waiting
      assert Registry.lookup(TaskRegistry, task.id) == []
    end

    test "valid human output can complete the workflow when the next step is final" do
      %{user: user, project: _project, task: task} =
        setup_human_input_workflow(next_final?: true)

      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [waiting_execution] = executions_for_task(task.id)

      assert {:ok, _completed} =
               HumanInput.resume(user.id, waiting_execution.id, %{"approved" => true})

      resumed_pid = wait_for_orchestrator(task.id)
      assert is_pid(resumed_pid)

      wait_until(
        fn -> Repo.get!(Sacrum.Repo.Schemas.Task, task.id).completed_at != nil end,
        "task completion after human_input resume"
      )

      assert [task_run] = Repo.all(from(run in TaskRun, where: run.task_id == ^task.id))
      assert task_run.status == :completed
      assert task_run.outcome_kind == "completed"
    end
  end

  describe "human_input resolution by artifact attach" do
    defp setup_artifact_gate(opts \\ []) do
      setup_human_input_workflow(
        Keyword.merge(
          [
            human_config: %{"artifact" => "resolution", "output_schema" => @approval_schema}
          ],
          opts
        )
      )
    end

    defp park_at_gate(%{user: user, task: task}) do
      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [waiting_execution] = executions_for_task(task.id)
      waiting_execution
    end

    defp attach_artifact(user, project, subject_type, subject_id, logical_name, body) do
      Accounts.Artifacts.create_and_link(
        user.id,
        project.id,
        %{filename: "#{logical_name}.json", body: body},
        %{subject_type: subject_type, subject_id: subject_id, logical_name: logical_name}
      )
    end

    defp artifact_count do
      Repo.aggregate(Sacrum.Repo.Schemas.Artifact, :count)
    end

    defp assert_still_waiting(task, waiting_execution) do
      reloaded_execution = Repo.get!(StepExecution, waiting_execution.id)
      assert reloaded_execution.status == "waiting"
      assert reloaded_execution.output == nil

      task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
      assert task_run.status == :waiting
      assert task_run.latest_step_execution_id == waiting_execution.id
    end

    test "a conforming artifact completes the execution and advances the TaskRun" do
      %{user: user, project: project, task: task, next_step: next_step} =
        context = setup_artifact_gate()

      subscribe_daemon(task)
      waiting_execution = park_at_gate(context)
      assert %HumanInputConfig{role: nil, question: nil} = waiting_execution.config
      task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))

      assert {:ok, %{artifact: artifact, link: link}} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 waiting_execution.id,
                 "resolution",
                 ~s({"approved": true})
               )

      assert artifact.logical_name == "resolution"
      assert link.subject_id == waiting_execution.id

      wait_for_execution_count(task.id, 2)
      [completed_gate, next_execution] = executions_for_task(task.id)
      assert completed_gate.id == waiting_execution.id
      assert completed_gate.status == "completed"
      assert completed_gate.output == ~s({"approved":true})

      assert next_execution.step_id == next_step.id
      assert next_execution.task_run_id == task_run.id

      assert_run_step_for(next_execution.id, "after_human_input")

      assert {:ok, :stopped} = Orchestrator.stop(task.id)
      wait_for_registry_clear(task.id)
    end

    test "a non-conforming artifact is rejected with schema errors and not stored" do
      %{user: user, project: project, task: task} = context = setup_artifact_gate()
      waiting_execution = park_at_gate(context)
      count_before = artifact_count()

      assert {:error, {:invalid_human_input, {:validation_failed, [violation]}}} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 waiting_execution.id,
                 "resolution",
                 ~s({"approved": "yes"})
               )

      assert violation =~ "#/approved"
      assert artifact_count() == count_before
      assert_still_waiting(task, waiting_execution)
    end

    test "a body that is not JSON is rejected and not stored" do
      %{user: user, project: project, task: task} = context = setup_artifact_gate()
      waiting_execution = park_at_gate(context)
      count_before = artifact_count()

      assert {:error, {:invalid_human_input_json, %Jason.DecodeError{}}} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 waiting_execution.id,
                 "resolution",
                 "approved"
               )

      assert artifact_count() == count_before
      assert_still_waiting(task, waiting_execution)
    end

    test "attaching to a gate that already completed is a not-waiting conflict" do
      %{user: user, project: project, task: task} =
        context = setup_artifact_gate(next_final?: true)

      waiting_execution = park_at_gate(context)

      assert {:ok, _completed} =
               HumanInput.resume(user.id, waiting_execution.id, %{"approved" => true})

      wait_until(
        fn -> Repo.get!(Sacrum.Repo.Schemas.Task, task.id).completed_at != nil end,
        "task completion after human_input resume"
      )

      count_before = artifact_count()

      assert {:error, :human_input_execution_not_waiting} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 waiting_execution.id,
                 "resolution",
                 ~s({"approved": false})
               )

      assert artifact_count() == count_before
      assert Repo.get!(StepExecution, waiting_execution.id).output == ~s({"approved":true})
    end

    test "attaching to a gate whose run was stopped is a not-waiting conflict" do
      %{user: user, project: project, task: task} = context = setup_artifact_gate()
      waiting_execution = park_at_gate(context)

      assert {:ok, _} = Orchestrator.stop(task.id)
      assert Repo.get!(StepExecution, waiting_execution.id).status == "cancelled"

      assert {:error, :human_input_execution_not_waiting} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 waiting_execution.id,
                 "resolution",
                 ~s({"approved": true})
               )
    end

    test "a loop-back gate is resolved by an artifact attached to the new execution only" do
      %{user: user, task: task, human_step: human_step} = setup_human_input_review_loop()

      project = Repo.get!(Sacrum.Repo.Schemas.Project, task.project_id)
      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [first_gate] = executions_for_task(task.id)

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 first_gate.id,
                 "resolution",
                 ~s({"decision": "revise", "notes": "tighten the scope"})
               )

      wait_for_execution_count(task.id, 3)
      wait_for_registry_clear(task.id)
      [_first_gate, _route, second_gate] = executions_for_task(task.id)
      assert second_gate.status == "waiting"
      assert second_gate.handoff == %{"notes" => "tighten the scope"}

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 second_gate.id,
                 "resolution",
                 ~s({"decision": "done", "notes": "looks good"})
               )

      wait_until(
        fn -> Repo.get!(Sacrum.Repo.Schemas.Task, task.id).completed_at != nil end,
        "task completion after the second gate"
      )

      gates =
        task.id
        |> executions_for_task()
        |> Enum.filter(&(&1.step_id == human_step.id))

      assert Enum.map(gates, &{&1.id, &1.status, Jason.decode!(&1.output)["decision"]}) == [
               {first_gate.id, "completed", "revise"},
               {second_gate.id, "completed", "done"}
             ]
    end

    test "artifacts with another logical name or subject do not resolve the gate" do
      %{user: user, project: project, task: task} = context = setup_artifact_gate()
      waiting_execution = park_at_gate(context)

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 waiting_execution.id,
                 "notes",
                 "not json"
               )

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "task",
                 task.id,
                 "resolution",
                 ~s({"approved": true})
               )

      assert_still_waiting(task, waiting_execution)
      assert Registry.lookup(TaskRegistry, task.id) == []
    end
  end

  describe "transition to next step on daemon completion" do
    test "creates a new started execution and broadcasts run_step for step_2" do
      %{user: user, project: project, steps: [_s1, s2, _s3], task: task} =
        setup_linear_workflow(step_count: 3)

      subscribe_daemon(task)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)
      first_exec = latest_started_execution(task.id)
      assert_run_step_for(first_exec.id, "step_1")

      simulate_daemon_completion(task.id, project.id, "step 1 output")

      wait_for_state(pid, :executing)

      task_after = Repo.get!(Sacrum.Repo.Schemas.Task, task.id)
      assert task_after.current_step_id == s2.id

      executions = executions_for_task(task.id)
      assert length(executions) == 2
      [_completed_first, second] = executions
      assert second.step_name == "step_2"
      assert second.status == "started"
      assert second.id != first_exec.id

      assert_run_step_for(second.id, "step_2")
    end

    test "a mid-run daemon limit change blocks the stale orchestrator's next slot request" do
      %{user: user, project: project, steps: [_s1, s2, _s3], task: task} =
        setup_linear_workflow(step_count: 3)

      daemon_id = Sacrum.Repo.Schemas.Task.workspace_daemon(task)
      {:ok, _daemon} = Accounts.Daemons.set_max_concurrency(user.id, daemon_id, 2)

      subscribe_daemon(task)
      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)
      first_exec = latest_started_execution(task.id)
      assert_run_step_for(first_exec.id, "step_1")

      {:ok, held_slot} =
        ExecutionPool.request_slot(self(), :infinity,
          daemon_id: daemon_id,
          daemon_max_concurrency: 2,
          attempt_id: Ecto.UUID.generate()
        )

      on_exit(fn -> ExecutionPool.release_slot(held_slot) end)
      assert ExecutionPool.pool_status().per_daemon[daemon_id].in_use == 2

      {:ok, _daemon} = Accounts.Daemons.set_max_concurrency(user.id, daemon_id, 1)
      assert ExecutionPool.pool_status().per_daemon[daemon_id].configured == 1

      simulate_daemon_completion(task.id, project.id, "step 1 output")
      wait_for_queue_length(1)

      assert Repo.get!(Sacrum.Repo.Schemas.Task, task.id).current_step_id == s2.id
      assert ExecutionPool.pool_status().per_daemon[daemon_id].in_use == 1
      assert ExecutionPool.pool_status().per_daemon[daemon_id].configured == 1
      refute_receive %Phoenix.Socket.Broadcast{event: "run_step"}, 100

      :ok = ExecutionPool.release_slot(held_slot)
      wait_for_state(pid, :executing)
      second_exec = latest_started_execution(task.id)
      assert second_exec.step_name == "step_2"
      assert_run_step_for(second_exec.id, "step_2")
      assert ExecutionPool.pool_status().per_daemon[daemon_id].in_use == 1

      simulate_daemon_completion(task.id, project.id, "step 2 output")
    end
  end

  describe "stop boundary orchestration" do
    test "ends one TaskRun at the boundary and starts a distinct run past it" do
      %{
        user: user,
        project: project,
        work_step: work_step,
        stop_step: stop_step,
        loop_step: loop_step,
        task: task
      } = setup_stop_boundary_workflow()

      subscribe_daemon(task)

      first_pid = start_orchestrator(task, user)
      wait_for_state(first_pid, :executing)
      first_execution = latest_started_execution(task.id)
      assert first_execution.step_id == work_step.id
      assert first_execution.step_type == :llm_inference
      assert_run_step_for(first_execution.id, "work")

      simulate_daemon_completion(task.id, project.id, "iteration complete")
      wait_for_exit(first_pid)
      wait_for_registry_clear(task.id)

      first_run = Repo.get!(TaskRun, first_execution.task_run_id)
      task_at_boundary = Repo.get!(Sacrum.Repo.Schemas.Task, task.id)

      assert first_run.status == :stopped
      assert first_run.outcome_kind == "run_boundary"
      assert first_run.outcome_context["reason"] == "stop_step"
      assert first_run.outcome_context["step_id"] == stop_step.id
      assert task_at_boundary.current_step_id == stop_step.id
      assert is_nil(task_at_boundary.completed_at)

      work_step_id = work_step.id

      assert [%StepExecution{step_id: ^work_step_id, status: "completed"}] =
               executions_for_task(task.id)

      drain_run_step_broadcasts()

      second_pid = start_orchestrator(task_at_boundary, user)
      wait_for_state(second_pid, :executing)
      second_execution = latest_started_execution(task.id)
      assert second_execution.step_id == loop_step.id
      assert second_execution.step_type == :llm_inference
      assert second_execution.task_run_id != first_run.id
      assert_run_step_for(second_execution.id, "loop_start")

      simulate_daemon_completion(task.id, project.id, "second iteration complete")
      wait_for_exit(second_pid)
      wait_for_registry_clear(task.id)

      second_run = Repo.get!(TaskRun, second_execution.task_run_id)
      assert second_run.status == :stopped
      assert second_run.outcome_kind == "run_boundary"
      assert second_run.outcome_context["step_id"] == stop_step.id
      assert Repo.get!(Sacrum.Repo.Schemas.Task, task.id).current_step_id == stop_step.id

      assert [first, second] = executions_for_task(task.id)
      assert first.task_run_id == first_run.id
      assert second.task_run_id == second_run.id
      assert first.status == "completed"
      assert second.status == "completed"
    end
  end

  describe "stop then restart" do
    test "marks in-flight execution cancelled, leaves current_step intact, and re-dispatches the same step on restart" do
      %{user: user, project: _project, steps: [s1 | _], task: task} =
        setup_linear_workflow(step_count: 3)

      subscribe_daemon(task)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)
      first_exec = latest_started_execution(task.id)
      assert_run_step_for(first_exec.id, "step_1")

      assert {:ok, :stopped} = Orchestrator.stop(task.id)
      wait_for_exit(pid)
      wait_for_registry_clear(task.id)

      cancelled = Repo.get!(StepExecution, first_exec.id)
      assert cancelled.status == "cancelled"

      task_after_stop = Repo.get!(Sacrum.Repo.Schemas.Task, task.id)
      assert task_after_stop.current_step_id == s1.id

      drain_run_step_broadcasts()

      pid2 = start_orchestrator(task_after_stop, user)
      wait_for_state(pid2, :executing)

      executions = executions_for_task(task.id)
      assert length(executions) == 2

      [first, second] = executions
      assert first.id == first_exec.id
      assert first.status == "cancelled"
      assert second.step_name == "step_1"
      assert second.status == "started"
      assert second.id != first_exec.id

      assert_run_step_for(second.id, "step_1")
    end

    test "stop is idempotent and terminates the FSM" do
      %{user: user, project: _project, task: task} =
        setup_linear_workflow(step_count: 1, finish_last_step: false)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)

      # First stop terminates the FSM and cancels the in-flight execution
      assert {:ok, :stopped} = Orchestrator.stop(task.id)
      wait_for_exit(pid)
      wait_for_registry_clear(task.id)

      # Second stop hits the not-running branch
      assert {:ok, :not_running} = Orchestrator.stop(task.id)
    end
  end

  describe "execution failure retry" do
    test "retries render and persist the same task artifact ID" do
      %{user: user, project: project, task: task} =
        setup_linear_workflow(
          step_count: 1,
          finish_last_step: false,
          first_prompt:
            ~s|Retry task={{ artifacts["task_run"]["result"].id }} previous={{ artifacts["step_execution"]["history"][0]["result"].id }} older={{ artifacts["step_execution"]["history"][1]["result"].id }}|
        )

      {:ok, task_run} = Accounts.TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})

      {:ok, %{artifact: artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "retry-task-run-result.json", body: "private retry task-run body"},
          %{subject_type: "task_run", subject_id: task_run.id, logical_name: "result"}
        )

      first_expected = "Retry task=#{artifact.id} previous= older="
      subscribe_daemon(task)

      pid = start_orchestrator(task, user, task_run_id: task_run.id)
      wait_for_state(pid, :executing)
      first_exec = latest_started_execution(task.id)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "run_step",
                       payload: %{id: first_id, prompt: ^first_expected}
                     },
                     1500

      assert first_id == first_exec.id
      assert first_exec.config.prompt == first_expected

      {:ok, %{artifact: first_artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "first-step-result.json", body: "private first execution body"},
          %{
            subject_type: "step_execution",
            subject_id: first_exec.id,
            logical_name: "result"
          }
        )

      simulate_daemon_failure(task.id, project.id)
      wait_for_execution_count(task.id, 2)

      [_failed, retry] = executions_for_task(task.id)
      retry_expected = "Retry task=#{artifact.id} previous=#{first_artifact.id} older="
      assert retry.config.prompt == retry_expected

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "run_step",
                       payload: %{id: retry_id, prompt: ^retry_expected}
                     },
                     1500

      assert retry_id == retry.id

      {:ok, %{artifact: retry_artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "retry-step-result.json", body: "private retry execution body"},
          %{
            subject_type: "step_execution",
            subject_id: retry.id,
            logical_name: "result"
          }
        )

      simulate_daemon_failure(task.id, project.id)
      wait_for_execution_count(task.id, 3)

      [_first_failed, _second_failed, second_retry] = executions_for_task(task.id)

      second_retry_expected =
        "Retry task=#{artifact.id} previous=#{retry_artifact.id} older=#{first_artifact.id}"

      assert second_retry.config.prompt == second_retry_expected

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "run_step",
                       payload: %{
                         id: second_retry_id,
                         prompt: ^second_retry_expected
                       }
                     },
                     1500

      assert second_retry_id == second_retry.id
      refute second_retry.config.prompt =~ "private first execution body"
      refute second_retry.config.prompt =~ "private retry execution body"
    end

    test "single failure inserts a fresh started execution and re-broadcasts run_step for the same step" do
      %{user: user, project: project, steps: [s1 | _], task: task} =
        setup_linear_workflow(step_count: 1, finish_last_step: false)

      subscribe_daemon(task)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)
      first_exec = latest_started_execution(task.id)
      assert_run_step_for(first_exec.id, "step_1")

      simulate_daemon_failure(task.id, project.id)
      wait_for_execution_count(task.id, 2)

      assert {:executing, _} = :sys.get_state(pid)

      executions = executions_for_task(task.id)
      assert length(executions) == 2

      [failed, retry] = executions
      assert failed.id == first_exec.id
      assert failed.status == "failed"
      assert retry.status == "started"
      assert retry.step_id == s1.id
      assert retry.id != first_exec.id

      task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
      assert failed.task_run_id == task_run.id
      assert retry.task_run_id == task_run.id
      assert task_run.status == :executing
      assert task_run.latest_step_execution_id == retry.id
      assert task_run.outcome_kind == nil
      assert task_run.outcome_context == %{}

      assert_run_step_for(retry.id, "step_1")
    end

    test "five consecutive failures exhaust retries: FSM goes :failed and no further run_step fires" do
      %{user: user, project: project, task: task} =
        setup_linear_workflow(step_count: 1, finish_last_step: false)

      subscribe_daemon(task)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)

      for n <- 1..4 do
        simulate_daemon_failure(task.id, project.id)
        wait_for_execution_count(task.id, n + 1)
      end

      # Lose the FSM before it sees the final committed failure.
      :gen_statem.stop(pid)
      simulate_daemon_failure(task.id, project.id)
      recovered = start_orchestrator(task, user)
      wait_for_exit(recovered)

      executions = executions_for_task(task.id)
      assert length(executions) == 5
      assert Enum.all?(executions, &(&1.status in ["started", "failed"]))
      failed_execution = List.last(executions)
      assert failed_execution.status == "failed"

      failed_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
      assert failed_run.status == :failed
      assert failed_run.latest_step_execution_id == failed_execution.id
      assert failed_run.outcome_kind == "retry_exhausted"

      assert failed_run.outcome_context["failed_execution_id"] == failed_execution.id
      assert failed_run.outcome_context["current_step_id"] == failed_execution.step_id
      assert failed_run.outcome_context["current_attempt"] == 5
      assert failed_run.outcome_context["max_attempts"] == 5
      assert failed_run.outcome_context["execution_found"]
      refute Map.has_key?(failed_run.outcome_context, "output_preview")
      refute Map.has_key?(failed_run.outcome_context, "logs")

      assert Repo.get!(Sacrum.Repo.Schemas.Task, task.id).completed_at == nil

      drain_run_step_broadcasts()
      refute_receive %Phoenix.Socket.Broadcast{event: "run_step"}, 50
    end

    test "successful completion resets the retry counter so the next step gets a full retry budget" do
      %{user: user, project: project, steps: [s1, s2, s3], task: task} =
        setup_linear_workflow(step_count: 3)

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)
      assert Repo.get!(Sacrum.Repo.Schemas.Task, task.id).current_step_id == s1.id

      # 4 failures on step_1 then a completion (5 executions for step_1)
      for n <- 1..4 do
        simulate_daemon_failure(task.id, project.id)
        wait_for_execution_count(task.id, n + 1)
      end

      simulate_daemon_completion(task.id, project.id, "step_1 recovered")

      wait_for_state(pid, :executing)
      assert Repo.get!(Sacrum.Repo.Schemas.Task, task.id).current_step_id == s2.id

      # If the counter didn't reset, even a single failure here would push to :failed
      # because run_retry_attempt would already be 4 from the prior step.
      simulate_daemon_failure(task.id, project.id)
      wait_for_execution_count(task.id, 7)
      assert {:executing, _} = :sys.get_state(pid)

      simulate_daemon_completion(task.id, project.id, "step_2 done")
      wait_for_exit(pid)

      completed_task = Repo.get!(Sacrum.Repo.Schemas.Task, task.id)
      assert completed_task.completed_at != nil
      refute Enum.any?(executions_for_task(task.id), &(&1.step_id == s3.id))
    end
  end

  describe "step transition session directives" do
    test "resume continues the source step's conversation in the destination" do
      %{user: user, task: task} = setup_edge_session(&%{"mode" => "resume", "step_id" => &1.id})

      pid = start_orchestrator(task, user)
      first = complete_first_turn(pid, task, "native-a")
      second = second_execution(task.id)

      assert first.conversation_root_execution_id == first.id
      assert second.resume_session_id == "native-a"
      assert second.conversation_root_execution_id == first.id
      assert second.forked_from_execution_id == nil

      second_id = second.id

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "run_step",
                       payload: %{
                         id: ^second_id,
                         session: %{mode: "resume", resume_id: "native-a"}
                       }
                     },
                     1500
    end

    test "fork records the forked turn and roots a new conversation at the destination" do
      %{user: user, task: task} = setup_edge_session(&%{"mode" => "fork", "step_id" => &1.id})

      pid = start_orchestrator(task, user)
      first = complete_first_turn(pid, task, "native-a")
      second = second_execution(task.id)

      assert second.resume_session_id == "native-a"
      assert second.forked_from_execution_id == first.id
      assert second.conversation_root_execution_id == second.id
    end

    test "an edge without a directive starts a new conversation" do
      assert_new_conversation(setup_edge_session(fn _s1 -> nil end))
    end

    test "an edge with mode new starts a new conversation" do
      assert_new_conversation(setup_edge_session(fn _s1 -> %{"mode" => "new"} end))
    end

    test "resume without a completed turn fails dispatch and starts no conversation" do
      # The destination, which the directive names by default, has no
      # completed turn in this run.
      %{user: user, task: task} = setup_edge_session(fn _s1 -> %{"mode" => "resume"} end)

      pid = start_orchestrator(task, user)
      complete_first_turn(pid, task, "native-a")
      wait_for_exit(pid)

      assert [%{status: "completed"}] = executions_for_task(task.id)
      refute_receive %Phoenix.Socket.Broadcast{event: "run_step"}, 100
    end

    test "resume of a turn on another harness fails dispatch" do
      %{user: user, task: task} = setup_edge_session(&%{"mode" => "resume", "step_id" => &1.id})

      pid = start_orchestrator(task, user)
      wait_for_state(pid, :executing)

      task.id
      |> latest_started_execution()
      |> Ecto.Changeset.change(harness: "claude", native_session_id: "native-a")
      |> Repo.update!()

      simulate_daemon_completion(task.id, task.project_id, "step 1 output")
      wait_for_exit(pid)

      assert [%{status: "completed"}] = executions_for_task(task.id)
    end

    test "a restart between the advance and dispatch re-enters along the edge and a retry re-enters as the failed attempt did" do
      %{user: user, project: project, task: task, steps: [s1, s2, _s3]} =
        setup_edge_session(&%{"mode" => "resume", "step_id" => &1.id})

      {:ok, task_run} =
        Accounts.TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})

      # The state a crash leaves after committing step_1 -> step_2.
      {:ok, first} =
        Accounts.StepExecutions.insert(user.id, %{
          task_id: task.id,
          task_run_id: task_run.id,
          project_id: project.id,
          workflow_id: task.workflow_id,
          step_id: s1.id,
          step_name: s1.name,
          step_type: :llm_inference,
          harness: s1.harness,
          status: "completed"
        })

      first =
        first
        |> Ecto.Changeset.change(
          native_session_id: "native-a",
          conversation_root_execution_id: first.id
        )
        |> Repo.update!()

      task_run
      |> TaskRun.update_changeset(%{latest_step_execution_id: first.id})
      |> Repo.update!()

      task = Repo.update!(Ecto.Changeset.change(task, current_step_id: s2.id))

      pid = start_orchestrator(task, user, task_run_id: task_run.id)
      wait_for_state(pid, :executing)
      second = second_execution(task.id)

      assert second.step_id == s2.id
      assert second.resume_session_id == "native-a"
      assert second.conversation_root_execution_id == first.id

      simulate_daemon_failure(task.id, project.id)
      wait_for_execution_count(task.id, 3)
      [_first, _failed, retry] = executions_for_task(task.id)

      assert retry.step_id == s2.id
      assert retry.resume_session_id == "native-a"
      assert retry.conversation_root_execution_id == first.id
    end
  end

  describe "stop step session directives" do
    test "resume continues the boundary run's conversation in the new run" do
      %{user: user, task: task, work_step: work, loop_step: loop} =
        fixture = setup_stop_session(&%{"mode" => "resume", "step_id" => &1.id})

      first = run_to_boundary(fixture, "native-a")
      second_pid = start_orchestrator(Repo.get!(Sacrum.Repo.Schemas.Task, task.id), user)
      wait_for_state(second_pid, :executing)
      second = latest_started_execution(task.id)
      second_run = Repo.get!(TaskRun, second.task_run_id)

      assert second.step_id == loop.id
      assert second_run.id != first.task_run_id

      assert second_run.entry_session == %{
               "mode" => "resume",
               "step_id" => work.id,
               "task_run_id" => first.task_run_id
             }

      assert second.resume_session_id == "native-a"
      assert second.conversation_root_execution_id == first.id
      assert second.forked_from_execution_id == nil

      second_id = second.id

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "run_step",
                       payload: %{
                         id: ^second_id,
                         session: %{mode: "resume", resume_id: "native-a"}
                       }
                     },
                     1500
    end

    test "fork roots a new conversation forked from the boundary run's turn" do
      %{user: user, task: task} =
        fixture = setup_stop_session(&%{"mode" => "fork", "step_id" => &1.id})

      first = run_to_boundary(fixture, "native-a")
      second_pid = start_orchestrator(Repo.get!(Sacrum.Repo.Schemas.Task, task.id), user)
      wait_for_state(second_pid, :executing)
      second = latest_started_execution(task.id)

      assert second.resume_session_id == "native-a"
      assert second.forked_from_execution_id == first.id
      assert second.conversation_root_execution_id == second.id
    end

    test "a restart between the bypass and dispatch still enters the boundary run's conversation" do
      %{user: user, project: project, task: task, work_step: work, loop_step: loop} =
        fixture = setup_stop_session(&%{"mode" => "resume", "step_id" => &1.id})

      first = run_to_boundary(fixture, "native-a")

      # The state a crash leaves after committing the bypass.
      {:ok, task_run} =
        Accounts.TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})

      task_run
      |> TaskRun.entry_session_changeset(%{
        "mode" => "resume",
        "step_id" => work.id,
        "task_run_id" => first.task_run_id
      })
      |> Repo.update!()

      task =
        Repo.update!(
          Ecto.Changeset.change(Repo.get!(Sacrum.Repo.Schemas.Task, task.id),
            current_step_id: loop.id
          )
        )

      pid = start_orchestrator(task, user, task_run_id: task_run.id)
      wait_for_state(pid, :executing)
      second = latest_started_execution(task.id)

      assert second.task_run_id == task_run.id
      assert second.step_id == loop.id
      assert second.resume_session_id == "native-a"
      assert second.conversation_root_execution_id == first.id
    end

    test "a boundary run without a completed turn for the step fails instead of starting anew" do
      # The directive names loop_start, which the boundary run never ran.
      %{user: user, task: task, loop_step: loop} =
        fixture =
        setup_stop_session(fn _work -> nil end, &%{"mode" => "resume", "step_id" => &1.id})

      _first = run_to_boundary(fixture, "native-a")
      second_pid = start_orchestrator(Repo.get!(Sacrum.Repo.Schemas.Task, task.id), user)
      wait_for_exit(second_pid)

      assert [%{status: "completed"}] = executions_for_task(task.id)

      run =
        Repo.one!(
          from(r in TaskRun,
            where: r.task_id == ^task.id,
            order_by: [desc: r.inserted_at],
            limit: 1
          )
        )

      assert run.status == :failed
      assert run.entry_session["step_id"] == loop.id
      assert run.outcome_kind == "dispatch_failed"
      assert run.outcome_context["reason"] == loop.id
    end
  end

  # step_1 -> step_2 -> finish, where the step_1 -> step_2 edge carries
  # `session_for.(step_1)`.
  defp setup_edge_session(session_for) do
    fixture = setup_linear_workflow(step_count: 3)
    [s1, s2, _s3] = fixture.steps

    {:ok, _transitions} =
      Accounts.WorkflowSteps.sync_transitions(s1, [
        %{to_step_id: s2.id, session: session_for.(s1)}
      ])

    subscribe_daemon(fixture.task)
    fixture
  end

  # work -> stop -> loop_start -> stop, where the stop -> loop_start edge
  # carries `session_for.(source)`; `source` is work unless `source_for` picks
  # loop_start.
  defp setup_stop_session(session_for, source_for \\ nil) do
    fixture = setup_stop_boundary_workflow()
    source = if source_for, do: fixture.loop_step, else: fixture.work_step
    session = if source_for, do: source_for.(source), else: session_for.(source)

    {:ok, _transitions} =
      Accounts.WorkflowSteps.sync_transitions(fixture.stop_step, [
        %{to_step_id: fixture.loop_step.id, session: session}
      ])

    subscribe_daemon(fixture.task)
    fixture
  end

  # Runs the first TaskRun up to the stop step, completing the work turn with
  # `native_session_id`.
  defp run_to_boundary(%{user: user, task: task}, native_session_id) do
    pid = start_orchestrator(task, user)
    wait_for_state(pid, :executing)
    first = latest_started_execution(task.id)
    {:ok, _first} = Accounts.StepExecutions.update(first, %{native_session_id: native_session_id})
    simulate_daemon_completion(task.id, task.project_id, "iteration complete")
    wait_for_exit(pid)
    wait_for_registry_clear(task.id)
    drain_run_step_broadcasts()
    Repo.get!(StepExecution, first.id)
  end

  defp complete_first_turn(pid, task, native_session_id) do
    wait_for_state(pid, :executing)
    first = latest_started_execution(task.id)
    assert_run_step_for(first.id, "step_1")

    {:ok, _first} = Accounts.StepExecutions.update(first, %{native_session_id: native_session_id})
    simulate_daemon_completion(task.id, task.project_id, "step 1 output")
  end

  describe "human_input resolution drafts" do
    @draft_schema %{
      "type" => "object",
      "properties" => %{
        "approved" => %{"type" => "boolean"},
        "reason" => %{"type" => "string"},
        "labels" => %{"type" => "array", "items" => %{"type" => "string", "enum" => ["a", "b"]}}
      },
      "required" => ["approved", "reason"]
    }

    defp park_draft_gate(opts \\ []) do
      schema = Keyword.get(opts, :schema, @draft_schema)

      context =
        setup_human_input_workflow(
          next_final?: true,
          human_config: %{"artifact" => "resolution", "output_schema" => schema}
        )

      Map.put(context, :execution, park_at_gate(context))
    end

    test "set stores a field and reports what is still missing" do
      %{user: user, execution: execution} = park_draft_gate()

      assert {:ok, view} = Draft.set(user.id, execution.id, %{"approved" => true})
      assert view.values == %{"approved" => true}
      assert view.missing == ["reason"]
      assert view.invalid == []
      refute view.complete
      assert view.updated_at

      stored = Repo.get!(StepExecution, execution.id)
      assert stored.draft == %{"approved" => true}
      assert stored.draft_updated_at
    end

    test "null removes a key and the draft is readable" do
      %{user: user, execution: execution} = park_draft_gate()
      {:ok, _} = Draft.set(user.id, execution.id, %{"approved" => true, "reason" => "ok"})

      assert {:ok, %{values: %{"reason" => "ok"}, missing: ["approved"]}} =
               Draft.set(user.id, execution.id, %{"approved" => nil})

      assert {:ok, %{values: %{"reason" => "ok"}}} = Draft.get(user.id, execution.id)
    end

    test "an invalid value fails the whole patch with a path-prefixed violation" do
      %{user: user, execution: execution} = park_draft_gate()

      assert {:error, {:invalid_human_input, {:validation_failed, [violation]}}} =
               Draft.set(user.id, execution.id, %{"approved" => "yes", "reason" => "ok"})

      assert violation =~ "/approved"
      assert Repo.get!(StepExecution, execution.id).draft == %{}
    end

    test "a key that is not a schema property is rejected" do
      %{user: user, execution: execution} = park_draft_gate()

      assert {:error, {:unknown_draft_field, ["nope"]}} =
               Draft.set(user.id, execution.id, %{"nope" => 1, "approved" => true})

      assert Repo.get!(StepExecution, execution.id).draft == %{}
    end

    test "submit on an incomplete draft reports the missing fields and keeps waiting" do
      %{user: user, task: task, execution: execution} = park_draft_gate()
      {:ok, _} = Draft.set(user.id, execution.id, %{"approved" => true})

      assert {:error, {:draft_incomplete, ["reason"]}} = Draft.submit(user.id, execution.id)
      assert_still_waiting(task, execution)
    end

    test "submit resolves the gate with the draft as the artifact body" do
      %{user: user, task: task, execution: execution} = park_draft_gate()
      values = %{"approved" => true, "reason" => "fine", "labels" => ["a"]}
      {:ok, _} = Draft.set(user.id, execution.id, values)

      assert {:ok, %{complete: true}} = Draft.submit(user.id, execution.id)

      wait_for_registry_clear(task.id)
      gate = Repo.get!(StepExecution, execution.id)
      assert gate.status == "completed"
      assert Jason.decode!(gate.output) == values

      artifact = Repo.one!(Sacrum.Repo.Schemas.Artifact)
      assert artifact.filename == "resolution.json"
      assert Jason.decode!(artifact.body) == values
    end

    test "set and submit fail once the gate is resolved" do
      %{user: user, project: project, task: task, execution: execution} = park_draft_gate()

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 execution.id,
                 "resolution",
                 ~s({"approved": true, "reason": "r"})
               )

      wait_for_registry_clear(task.id)

      assert {:error, :human_input_execution_not_waiting} =
               Draft.set(user.id, execution.id, %{"approved" => false})

      assert {:error, :human_input_execution_not_waiting} = Draft.submit(user.id, execution.id)
    end

    test "a gate with a nested property is not draftable but still resolves by attach" do
      nested = %{
        "type" => "object",
        "properties" => %{"detail" => %{"type" => "object"}},
        "required" => ["detail"]
      }

      %{user: user, project: project, task: task, execution: execution} =
        park_draft_gate(schema: nested)

      refute HumanInputConfig.draftable?(execution.config)

      assert {:error, :human_input_not_draftable} =
               Draft.set(user.id, execution.id, %{"detail" => %{}})

      assert {:ok, _} =
               attach_artifact(
                 user,
                 project,
                 "step_execution",
                 execution.id,
                 "resolution",
                 ~s({"detail": {}})
               )

      wait_for_registry_clear(task.id)
    end

    test "a loop-back seeds the draft from the previous attempt, keeping valid keys" do
      %{user: user, task: task} = setup_human_input_review_loop()
      pid = start_orchestrator(task, user)
      wait_for_exit(pid)
      [first_gate] = executions_for_task(task.id)
      assert first_gate.draft == %{}

      assert {:ok, _} =
               HumanInput.resume(user.id, first_gate.id, %{
                 "decision" => "revise",
                 "notes" => "tighten the scope",
                 "extra" => 1
               })

      wait_for_execution_count(task.id, 3)
      wait_for_registry_clear(task.id)

      assert [_first, _route, second_gate] = executions_for_task(task.id)

      assert second_gate.draft == %{"decision" => "revise", "notes" => "tighten the scope"}
      assert second_gate.draft_updated_at
    end
  end

  defp second_execution(task_id) do
    wait_for_execution_count(task_id, 2)
    [_first, second] = executions_for_task(task_id)
    second
  end

  defp assert_new_conversation(%{user: user, task: task}) do
    pid = start_orchestrator(task, user)
    complete_first_turn(pid, task, "native-a")
    second = second_execution(task.id)

    assert second.resume_session_id == nil
    assert second.forked_from_execution_id == nil
    assert second.conversation_root_execution_id == second.id

    second_id = second.id

    assert_receive %Phoenix.Socket.Broadcast{
                     event: "run_step",
                     payload: %{id: ^second_id, session: %{mode: "new"}}
                   },
                   1500
  end
end
