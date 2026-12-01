defmodule Sacrum.Orchestrator.TaskRuns.StateTransitionsTest do
  use ExUnit.Case, async: true

  alias Sacrum.Orchestrator.TaskRuns.StateTransitions
  alias Sacrum.Repo.Schemas.TaskRun

  test "waiting_changeset marks a run waiting and records latest step execution" do
    latest_execution_id = Ecto.UUID.generate()

    changed =
      task_run_struct()
      |> StateTransitions.waiting_changeset(latest_execution_id)
      |> Ecto.Changeset.apply_changes()

    assert changed.status == :waiting
    assert changed.latest_step_execution_id == latest_execution_id
  end

  test "stopped_changeset marks a run stopped with stop timing" do
    stop_requested_at = DateTime.utc_now()

    changed =
      task_run_struct()
      |> StateTransitions.stopped_changeset(%{stop_requested_at: stop_requested_at})
      |> Ecto.Changeset.apply_changes()

    assert changed.status == :stopped
    assert changed.stop_requested_at == stop_requested_at
    assert changed.ended_at
  end

  test "run_boundary_changeset marks a run terminal without successful completion" do
    changed =
      task_run_struct()
      |> StateTransitions.run_boundary_changeset(%{
        outcome_context: %{"step_id" => Ecto.UUID.generate()}
      })
      |> Ecto.Changeset.apply_changes()

    assert changed.status == :stopped
    assert changed.ended_at
    assert changed.outcome_kind == "run_boundary"
    assert changed.outcome_context["step_id"]
    refute Sacrum.TaskRuns.Status.active?(changed.status)
    refute Sacrum.TaskRuns.Status.successful?(changed.status)
  end

  test "every lifecycle command respects terminal states and the stopping boundary" do
    now = ~U[2025-01-02 03:04:05.000000Z]

    commands = [
      {:waiting, &StateTransitions.waiting_changeset(&1, Ecto.UUID.generate())},
      {:completed, &StateTransitions.completed_changeset(&1, %{}, now)},
      {:stopped, &StateTransitions.stopped_changeset(&1, %{}, now)},
      {:stopped, &StateTransitions.run_boundary_changeset(&1, %{}, now)},
      {:failed, &StateTransitions.failed_changeset(&1, %{}, now)},
      {:failed, &StateTransitions.retry_exhausted_changeset(&1, %{}, now)}
    ]

    for source <- TaskRun.statuses(), {target, command} <- commands do
      run = %{task_run_struct() | status: source}
      changeset = command.(run)

      legal =
        source in [:queued, :waiting, :executing] or (source == :stopping and target == :stopped)

      assert changeset.valid? == legal, inspect({source, target})

      if legal do
        assert {:ok, result} = Ecto.Changeset.apply_action(changeset, :update)
        assert result.status == target
        if target != :waiting, do: assert(result.ended_at == now)
      else
        assert Keyword.has_key?(changeset.errors, :status)
      end
    end
  end

  test "all two-command histories follow the durable status model" do
    targets = TaskRun.statuses()

    for initial <- targets, first <- targets, second <- targets do
      Enum.reduce([first, second], {initial, %{task_run_struct() | status: initial}}, fn target,
                                                                                         {model,
                                                                                          row} ->
        result =
          row
          |> TaskRun.update_changeset(%{status: target})
          |> Ecto.Changeset.apply_action(:update)

        case model do
          current
          when current in [:queued, :waiting, :executing] or
                 (current == :stopping and target == :stopped) ->
            assert {:ok, %{status: ^target} = updated} = result
            {target, updated}

          _ ->
            assert {:error, rejected} = result
            assert Keyword.has_key?(rejected.errors, :status)
            {model, row}
        end
      end)
    end
  end

  test "changeset marks a run completed and preserves supplied outcome attrs" do
    task_run = task_run_struct()

    changed =
      task_run
      |> StateTransitions.completed_changeset(%{
        latest_step_execution_id: Ecto.UUID.generate(),
        outcome_kind: "workflow_completed",
        outcome_context: %{"final_step_id" => Ecto.UUID.generate()}
      })
      |> Ecto.Changeset.apply_changes()

    assert changed.status == :completed
    assert changed.ended_at
    assert changed.latest_step_execution_id
    assert changed.outcome_kind == "workflow_completed"
    assert changed.outcome_context["final_step_id"]
  end

  test "malformed and missing statuses each produce one validation error" do
    for value <- [nil, "invalid"] do
      changeset =
        TaskRun.update_changeset(%{task_run_struct() | status: :completed}, %{status: value})

      assert [_] = Keyword.get_values(changeset.errors, :status)
    end
  end

  defp task_run_struct do
    %TaskRun{
      id: Ecto.UUID.generate(),
      task_id: Ecto.UUID.generate(),
      project_id: Ecto.UUID.generate(),
      user_id: Ecto.UUID.generate(),
      status: :executing
    }
  end
end
