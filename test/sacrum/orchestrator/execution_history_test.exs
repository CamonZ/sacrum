defmodule Sacrum.Orchestrator.ExecutionHistoryTest do
  use Sacrum.DataCase, async: true

  import Sacrum.OrchestratorFixtures,
    only: [
      create_user: 0,
      create_project: 1,
      create_workflow: 2,
      create_step: 3,
      create_task: 3,
      create_task_run: 2,
      create_task_run: 3,
      create_step_execution: 5
    ]

  alias Sacrum.Orchestrator.ExecutionHistory

  # ===== Setup helpers =====

  # ===== Tests =====

  describe "build_execution_data/3 core context" do
    test "builds execution data with previous output and handoff" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)
      task_run = create_task_run(user, task)

      entered =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "started",
          "handoff" => %{"key" => "value"}
        })

      _previous =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "completed",
          "output" => "previous result"
        })

      data = ExecutionHistory.build_execution_data(task, entered, task_run)

      assert is_map(data)
      assert data[:previous][:output] == "previous result"
      assert data[:handoff] == %{"key" => "value"}
      assert data[:run_count] == 1
      assert data[:completed_count] == 1
      assert data[:failed_count] == 0
    end

    test "includes run counts in execution data" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)
      task_run = create_task_run(user, task)

      entered =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "started"
        })

      _completed1 =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "completed"
        })

      _completed2 =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "completed"
        })

      _failed =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "failed"
        })

      data = ExecutionHistory.build_execution_data(task, entered, task_run)

      assert data[:completed_count] == 2
      assert data[:failed_count] == 1
      assert data[:run_count] == 3
    end
  end

  describe "build_execution_data/3" do
    test "builds nearest-first history scoped to the current TaskRun" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)
      task_run = create_task_run(user, task)
      other_run = create_task_run(user, task, %{status: :completed})

      older =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "completed",
          "output" => "older"
        })

      newer =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "failed",
          "output" => "newer"
        })

      _other_run_execution =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => other_run.id,
          "status" => "completed",
          "output" => "other run"
        })

      current =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "started"
        })

      data = ExecutionHistory.build_execution_data(task, current, task_run)

      assert Enum.map(data[:history], & &1.id) == [newer.id, older.id]
      assert Enum.map(data[:history], & &1.output) == ["newer", "older"]
      assert data[:run_count] == 2
      assert data[:completed_count] == 1
      assert data[:failed_count] == 1
      refute Enum.any?(data[:history], &(&1.id == current.id))
      refute Enum.any?(data[:history], &(&1.output == "other run"))
    end

    test "does not include executions after a persisted current execution" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)
      task_run = create_task_run(user, task)

      prior =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "completed"
        })

      current =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "started"
        })

      _later =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => task_run.id,
          "status" => "completed"
        })

      data = ExecutionHistory.build_execution_data(task, current, task_run)

      assert [%{id: id}] = data[:history]
      assert id == prior.id
    end
  end

  describe "decode_prior_output/2" do
    test "decodes JSON output when schema is present" do
      output = "{\"key\": \"value\"}"
      schema = %{"type" => "object"}

      result = ExecutionHistory.decode_prior_output(output, schema)

      assert result == %{"key" => "value"}
    end

    test "returns raw output when schema is nil" do
      output = "plain text output"
      result = ExecutionHistory.decode_prior_output(output, nil)

      assert result == "plain text output"
    end

    test "returns raw output on decode failure" do
      invalid_json = "{invalid json"
      schema = %{"type" => "object"}

      result = ExecutionHistory.decode_prior_output(invalid_json, schema)

      assert result == invalid_json
    end

    test "handles non-binary output" do
      output = 123
      result = ExecutionHistory.decode_prior_output(output, nil)

      assert result == 123
    end
  end

  describe "put_handoff/2" do
    test "adds handoff when it is a map" do
      handoff = %{"key" => "value"}
      data = ExecutionHistory.put_handoff(%{}, handoff)

      assert data[:handoff] == handoff
    end

    test "does not add handoff when it is nil" do
      data = ExecutionHistory.put_handoff(%{}, nil)

      assert data == %{}
    end

    test "does not add handoff when it is not a map" do
      data = ExecutionHistory.put_handoff(%{}, "not a map")

      assert data == %{}
    end
  end

  describe "put_run_counts/3" do
    test "counts completed and failed executions" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)

      create_step_execution(user, task, workflow, step, %{"status" => "completed"})
      create_step_execution(user, task, workflow, step, %{"status" => "completed"})
      create_step_execution(user, task, workflow, step, %{"status" => "failed"})

      data = ExecutionHistory.put_run_counts(%{}, task.id, step.id)

      assert data[:completed_count] == 2
      assert data[:failed_count] == 1
      assert data[:run_count] == 3
    end

    test "returns zeros for new step with no executions" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      _step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)

      nonexistent_step_id = "00000000-0000-0000-0000-000000000000"
      data = ExecutionHistory.put_run_counts(%{}, task.id, nonexistent_step_id)

      assert data[:completed_count] == 0
      assert data[:failed_count] == 0
      assert data[:run_count] == 0
    end

    test "ignores non-terminal status executions" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)

      create_step_execution(user, task, workflow, step, %{"status" => "started"})
      create_step_execution(user, task, workflow, step, %{"status" => "dispatched"})

      data = ExecutionHistory.put_run_counts(%{}, task.id, step.id)

      assert data[:run_count] == 0
    end
  end
end
