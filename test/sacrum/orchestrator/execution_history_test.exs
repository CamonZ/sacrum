defmodule Sacrum.Orchestrator.ExecutionHistoryTest do
  use Sacrum.DataCase, async: true

  use ExUnitProperties

  import Sacrum.OrchestratorFixtures,
    only: [
      create_user: 0,
      create_project: 1,
      create_workflow: 2,
      create_step: 3,
      create_task: 3,
      create_task_run: 2,
      create_task_run: 3
    ]

  alias Sacrum.Orchestrator.ExecutionHistory

  alias Sacrum.QueryCounter
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Repo.Schemas.WorkflowStep.Config

  describe "run-scoped reference oracle" do
    setup do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step = create_step(user, workflow, %{})
      other_step = create_step(user, workflow, %{step_order: 2})
      task = create_task(user, project, workflow)
      run = create_task_run(user, task)
      other_run = create_task_run(user, task, %{status: :completed})

      %{
        user: user,
        task: task,
        step: step,
        other_step: other_step,
        run: run,
        other_run: other_run
      }
    end

    property "matches independent history ordering, previous selection and step counts in one query",
             ctx do
      statuses =
        ~w(queued dispatched started in_progress waiting cancelling completed failed cancelled stopped invalidated)

      spec =
        tuple(
          {member_of(statuses), member_of([:same, :legacy, :other]), boolean(), integer(0..2)}
        )

      check all(specs <- list_of(spec, max_length: 28), max_runs: 25) do
        specs = Enum.map(statuses, &{&1, :same, true, 0}) ++ specs
        rows = Enum.with_index(specs, &row_fixture(&1, &2, ctx))
        Repo.insert_all(StepExecution, rows)

        # The same tied timeline is observed before dispatch, and from persisted
        # cursors (including a completed current row and a cursor in the middle).
        for candidate <- [nil, Enum.at(rows, 5), Enum.at(rows, 6)] do
          execution =
            struct!(
              StepExecution,
              Map.merge(%{step_id: ctx.step.id, step_name: ctx.step.name}, candidate || %{})
            )

          assert_matches_oracle(ctx, execution, rows)
        end

        Repo.delete_all(from(e in StepExecution, where: e.task_id == ^ctx.task.id))
      end
    end

    test "history window retains whole-run counts and previous output beyond the oldest visible entry",
         ctx do
      specs = [
        {"completed", :legacy, true, 0},
        {"failed", :same, true, 1}
        | List.duplicate({"waiting", :other, true, 2}, 101)
      ]

      rows = Enum.with_index(specs, &row_fixture(&1, &2, ctx))
      Repo.insert_all(StepExecution, rows)
      candidate = %StepExecution{step_id: ctx.step.id, step_name: ctx.step.name}
      assert_matches_oracle(ctx, candidate, rows)
    end
  end

  defp row_fixture({status, kind, same_run?, tick}, index, ctx) do
    step = if kind == :other, do: ctx.other_step, else: ctx.step
    timestamp = DateTime.add(~U[2026-01-01 00:00:00.000000Z], tick, :second)

    {step_type, config} =
      case rem(index, 4) do
        0 ->
          {:structured_inference,
           %Config.StructuredInference{questions: %{"ready" => %{"type" => "noul"}}}}

        1 ->
          {:llm_inference, %Config.LlmInference{output_schema: %{"type" => "integer"}}}

        2 ->
          {:structured_inference, %Config.StructuredInference{questions: %{}}}

        3 ->
          {:llm_inference, nil}
      end

    # Vary UUID ordering independently from insertion order, reproducibly for a seed.
    <<prefix::binary-size(8), _rest::binary>> = :crypto.hash(:sha256, Integer.to_string(index))
    <<_::binary-size(8), namespace::binary-size(8)>> = Ecto.UUID.dump!(ctx.run.id)

    %{
      id: Ecto.UUID.load!(prefix <> namespace),
      user_id: ctx.user.id,
      project_id: ctx.task.project_id,
      task_id: ctx.task.id,
      workflow_id: ctx.task.workflow_id,
      task_run_id: if(same_run?, do: ctx.run.id, else: ctx.other_run.id),
      step_id: if(kind == :legacy, do: nil, else: step.id),
      step_name: step.name,
      step_type: step_type,
      config: config,
      status: status,
      output: Integer.to_string(index),
      duration_ms: index,
      inserted_at: timestamp,
      updated_at: timestamp
    }
  end

  defp assert_matches_oracle(ctx, execution, rows) do
    run =
      rows
      |> Enum.filter(&(&1.task_run_id == ctx.run.id))
      |> Enum.sort_by(&{&1.inserted_at, &1.id}, :desc)

    prior =
      if execution.id,
        do: Enum.drop(run, Enum.find_index(run, &(&1.id == execution.id)) + 1),
        else: run

    history =
      prior
      |> Enum.take(100)
      |> Enum.map(fn row ->
        row
        |> Map.take([:id, :step_id, :step_name, :status, :output, :duration_ms, :inserted_at])
        |> Map.put(:typed_output, expected_output(row))
      end)

    previous = Enum.find(run, &(&1.status == "completed" and &1.id != execution.id))

    step =
      Enum.filter(run, fn row ->
        case row.step_id do
          nil -> row.step_name == execution.step_name
          id -> id == execution.step_id
        end
      end)

    completed = Enum.count(step, &(&1.status == "completed"))
    failed = Enum.count(step, &(&1.status == "failed"))

    {data, [statement]} =
      QueryCounter.capture(fn ->
        ExecutionHistory.build_execution_data(ctx.task, execution, ctx.run)
      end)

    assert statement =~ "step_executions"
    assert data.history == history
    assert data.completed_count == completed
    assert data.failed_count == failed
    assert data.run_count == completed + failed
    assert Map.get(data, :previous) == if(previous, do: %{output: expected_output(previous)})
  end

  defp expected_output(%{
         config: %Config.StructuredInference{questions: questions},
         output: output
       })
       when map_size(questions) > 0, do: Jason.decode!(output)

  defp expected_output(%{config: %Config.LlmInference{output_schema: schema}, output: output})
       when is_map(schema), do: Jason.decode!(output)

  defp expected_output(%{output: output}), do: output

  test "malformed structured output supplies raw previous value and one diagnostic per execution" do
    row = %{
      id: Ecto.UUID.generate(),
      step_id: Ecto.UUID.generate(),
      step_name: "extract",
      status: "completed",
      output: "{bad",
      duration_ms: 2,
      inserted_at: DateTime.utc_now(),
      structured?: true,
      visible: true
    }

    execution = %StepExecution{step_id: row.step_id, step_name: row.step_name}
    data = ExecutionHistory.build([row], execution)
    assert [%{typed_output: "{bad"}] = data.history
    assert data.previous == %{output: "{bad"}
    assert data.diagnostics == [%{execution_id: row.id, reason: :invalid_json}]
    refute Map.has_key?(data, :handoff)
    handoff = %{"feedback" => "review"}
    assert ExecutionHistory.build([], %{execution | handoff: handoff}).handoff == handoff
  end
end
