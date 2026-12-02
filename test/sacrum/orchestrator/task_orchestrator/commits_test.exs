defmodule Sacrum.Orchestrator.TaskOrchestrator.CommitsTest do
  use Sacrum.DataCase, async: true

  alias Sacrum.Orchestrator.FSMData
  alias Sacrum.Orchestrator.TaskCompletion.Decision
  alias Sacrum.Orchestrator.TaskOrchestrator.Commits
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.QueryCounter
  alias Sacrum.Repo

  for source <- [:llm_inference, :wait_children], target <- [:finish, :stop] do
    test "#{source} -> #{target} locks the run exactly once, before writing the execution" do
      {data, source, target} = visit(unquote(source), unquote(target))
      now = ~U[2026-03-01 10:00:00.123456Z]
      decision = Decision.next_state_decision(target.id, data)

      {{:ok, changes}, sql} =
        QueryCounter.capture(fn -> Commits.advance(data, source, target.id, decision, now) end)

      [lock] =
        Enum.filter(
          sql,
          &(String.contains?(&1, ~s(FROM "task_runs")) and
              String.contains?(&1, "FOR UPDATE"))
        )

      execution_write =
        Enum.find_index(sql, &String.starts_with?(&1, ~s(UPDATE "step_executions")))

      assert is_integer(execution_write)
      assert Enum.find_index(sql, &(&1 == lock)) < execution_write
      refute Enum.any?(sql, &String.contains?(&1, ~s(FROM "workflow_steps")))

      assert changes.task.current_step_id == target.id
      assert changes.task_run.ended_at == now

      if target.step_type == :finish do
        assert changes.task.completed_at == now
        assert changes.task_run.status == :completed
      else
        assert changes.task.completed_at == nil
        assert changes.task_run.status == :stopped
      end

      execution = Repo.reload!(data.current_execution)
      assert execution.status == "completed"
      if source.step_type != :wait_children, do: assert(execution.advanced_at == now)
    end
  end

  test "a missing run returns an error without writing the task or execution" do
    {data, step, target} = visit(:llm_inference, :finish)
    data = %{data | task_run_id: Ecto.UUID.generate()}
    assert {:error, :task_run_not_found} = advance(data, step, target)
    assert Repo.reload!(data.task).current_step_id == step.id
    assert Repo.reload!(data.current_execution).advanced_at == nil
  end

  test "a stopped run rejects a stale terminal wait without completing its execution" do
    {data, step, target} = visit(:wait_children, :finish)
    Repo.update!(Ecto.Changeset.change(data.task_run, status: :stopped))
    assert {:error, :stale_cursor} = advance(data, step, target)
    assert Repo.reload!(data.task_run).status == :stopped
    assert Repo.reload!(data.current_execution).status == "waiting"
    assert Repo.reload!(data.task).current_step_id == step.id
  end

  defp advance(data, step, target),
    do: Commits.advance(data, step, target.id, Decision.next_state_decision(target.id, data))

  defp visit(source_type, target_type) do
    user = Fixtures.create_user()
    project = Fixtures.create_project(user)
    workflow = Fixtures.create_workflow(user, project)
    source = Fixtures.create_step(user, workflow, %{step_type: source_type})
    target = Fixtures.create_step(user, workflow, %{step_type: target_type, step_order: 2})
    task = Fixtures.create_task(user, project, workflow)
    run = Fixtures.create_task_run(user, task)
    status = if source_type == :wait_children, do: "waiting", else: "completed"

    execution =
      Fixtures.create_step_execution(user, task, workflow, source, %{
        "step_type" => source_type,
        "status" => status,
        "task_run_id" => run.id
      })

    run = Repo.update!(Ecto.Changeset.change(run, latest_step_execution_id: execution.id))

    data = %FSMData{
      task: task,
      user_id: user.id,
      project_id: project.id,
      task_run_id: run.id,
      task_run: run,
      steps: %{source.id => source, target.id => target},
      transitions: %{source.id => [target.id], target.id => [source.id]},
      current_execution_id: execution.id,
      current_execution: execution
    }

    {data, source, target}
  end
end
