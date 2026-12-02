defmodule Sacrum.Orchestrator.TaskCompletion.DecisionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.{FSMData, TaskCompletion}
  alias Sacrum.Orchestrator.TaskCompletion.Decision
  alias Sacrum.Repo.Schemas.{Task, WorkflowStep}

  property "only the destination step type determines dispatch, completion or a run boundary" do
    check all(prompt <- one_of([constant(nil), string(:printable)]), id <- string(:alphanumeric)) do
      for type <- WorkflowStep.step_types() do
        data = %FSMData{
          user_id: "user",
          task: %Task{},
          project_id: "project",
          steps: %{id => %{step_type: type, config: %{"prompt" => prompt}}}
        }

        {expected_decision, transition} =
          case type do
            :stop -> terminal_outcome("stop_step", "run_boundary", id, data)
            :finish -> terminal_outcome("finish_step", "completed", id, data)
            _ -> {{:next_state, :awaiting_execution}, {:next_state, :awaiting_execution, data}}
          end

        decision = Decision.next_state_decision(id, data)
        assert decision == expected_decision
        assert TaskCompletion.determine_next_state(id, data) == transition
      end

      data = %FSMData{user_id: "user", task: %Task{}, project_id: "project"}

      for {target, reason} <- [{nil, :no_current_step}, {id, {:step_not_found, id}}] do
        assert {:failed, ^reason} = Decision.next_state_decision(target, data)
        assert TaskCompletion.determine_next_state(target, data) == {:next_state, :failed, data}
      end
    end
  end

  defp terminal_outcome(reason, kind, id, data) do
    attrs = %{
      outcome_kind: kind,
      outcome_context: %{"reason" => reason, "current_step_id" => id, "step_id" => id}
    }

    {{:stop, :normal, attrs}, {:stop, :normal, data}}
  end

  property "the first completion time survives repeat completions in any order" do
    check all([first | later] <- list_of(integer(-100_000..100_000), min_length: 1)) do
      start = ~U[2026-01-01 00:00:00.000000Z]
      expected = DateTime.add(start, first, :microsecond)

      Enum.reduce([first | later], %Task{status: "ready"}, fn offset, task ->
        changeset = Decision.completion_changeset(task, DateTime.add(start, offset, :microsecond))
        completed = Ecto.Changeset.apply_changes(changeset)
        assert completed.completed_at == expected
        assert completed.status == "done"
        completed
      end)
    end
  end
end
