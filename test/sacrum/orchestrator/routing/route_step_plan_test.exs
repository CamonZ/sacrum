defmodule Sacrum.Orchestrator.Routing.RouteStepPlanTest do
  use ExUnit.Case, async: true

  alias Sacrum.Orchestrator.{FSMData, WorkflowGraph}
  alias Sacrum.Orchestrator.Routing.RouteStep
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun, Workflow, WorkflowStep}
  alias Sacrum.Routing.RouteContext

  test "each destination kind has the same task and effect semantics across workflow boundaries" do
    for mode <- [:intra_workflow, :inter_workflow],
        {kind, expected_decision, completed?} <- [
          {:execute, {:next_state, :awaiting_execution}, false},
          {:stop, :run_boundary, false},
          {:finish, :completed, true}
        ] do
      {data, input, target} = load_facts(mode, kind)
      assert {:ok, plan} = RouteStep.plan(data, input)
      task = Ecto.Changeset.apply_changes(plan.task)
      assert task.workflow_id == target.workflow_id
      assert task.current_step_id == target.id
      assert task.completed_at == if(completed?, do: input.now)
      assert plan.effects == if(completed?, do: [{:notify_task_completed, task.id}], else: [])
      assert plan.dest_graph == input.graph

      case expected_decision do
        {:next_state, _} ->
          assert plan.decision == expected_decision

        terminal ->
          assert {:stop, :normal, attrs} = plan.decision
          assert attrs.outcome_kind == Atom.to_string(terminal)
      end

      audit = Ecto.Changeset.apply_changes(plan.route_execution)
      assert audit.id == input.execution_id
      assert audit.step_id == data.task.current_step_id
      assert audit.task_run_id == input.provenance.task_run.id
    end
  end

  test "returns the decision failure for an entry step missing from the destination cache" do
    {data, input, target} = load_facts(:inter_workflow, :execute)
    input = %{input | graph: %{input.graph | steps: %{}}}
    assert RouteStep.plan(data, input) == {:error, {:step_not_found, target.id}}
  end

  defp load_facts(mode, kind) do
    owner = %Workflow{id: Ecto.UUID.generate()}
    destination = if mode == :intra_workflow, do: owner, else: %Workflow{id: Ecto.UUID.generate()}
    target = %WorkflowStep{id: Ecto.UUID.generate(), workflow_id: destination.id, step_type: kind}

    route = %WorkflowStep{
      id: Ecto.UUID.generate(),
      workflow_id: owner.id,
      step_type: :route,
      name: "Route"
    }

    task = %Task{id: Ecto.UUID.generate(), current_step_id: route.id, workflow_id: owner.id}
    data = %FSMData{task: task, user_id: Ecto.UUID.generate(), project_id: Ecto.UUID.generate()}

    graph = %WorkflowGraph{
      workflow: %{destination | workflow_steps: [target]},
      steps: %{target.id => target},
      transitions: %{route.id => [target.id], target.id => [target.id]},
      transition_sessions: %{}
    }

    transition =
      case mode do
        :intra_workflow -> %{type: mode, step_id: target.id}
        :inter_workflow -> %{type: mode, workflow_id: destination.id}
      end

    result = %{
      transition: transition,
      matched_rule_id: nil,
      used_default: true,
      handoff: nil,
      session: nil
    }

    {:ok, context} = RouteContext.build(%{}, %{"level" => "task", "tags" => []}, 1)

    input = %{
      graph: graph,
      target: target.id,
      result: result,
      program: %{version: 1, rules: [], default: result},
      context: context,
      provenance: %{
        task_run: %TaskRun{id: Ecto.UUID.generate()},
        source_execution: %StepExecution{id: Ecto.UUID.generate()},
        route_step: route
      },
      now: ~U[2026-01-01 00:00:00.000000Z],
      execution_id: Ecto.UUID.generate()
    }

    {data, input, target}
  end
end
