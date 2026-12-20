defmodule Sacrum.Accounts.SubtreeExecutionSummaryTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Sacrum.Accounts.{Projects, SessionLogs, StepExecutions, TaskRuns, Tasks, Workflows}
  alias Sacrum.QueryCounter
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias Sacrum.Repo.Users

  setup do
    user = create_user()
    {:ok, project} = Projects.insert(user.id, %{name: "Summary Project"})
    {:ok, workflow} = Workflows.insert(user.id, project.id, %{name: "Delivery"})

    %{user: user, project: project, workflow: workflow}
  end

  defp create_user do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Users.insert(%{
        email: "subtree-summary-#{suffix}@example.com",
        username: "subtreesummary#{suffix}",
        password: "password123"
      })

    user
  end

  defp create_task(user, project, attrs \\ %{}) do
    defaults = %{title: "Task #{System.unique_integer([:positive])}"}
    {:ok, task} = Tasks.insert(user.id, project.id, Map.merge(defaults, attrs))
    task
  end

  defp create_run(user, project, task, updated_at) do
    {:ok, run} = TaskRuns.insert(user.id, project.id, task.id, %{status: :completed})
    Repo.update_all(where(TaskRun, [tr], tr.id == ^run.id), set: [updated_at: updated_at])
    Repo.get!(TaskRun, run.id)
  end

  defp create_execution(user, project, workflow, task, task_run_id, inserted_at) do
    {:ok, execution} =
      StepExecutions.insert(user.id, %{
        task_id: task.id,
        project_id: project.id,
        workflow_id: workflow.id,
        task_run_id: task_run_id,
        step_name: "step",
        step_type: :llm_inference,
        status: "completed"
      })

    Repo.update_all(
      where(StepExecution, [e], e.id == ^execution.id),
      set: [inserted_at: inserted_at, updated_at: inserted_at]
    )

    Repo.get!(StepExecution, execution.id)
  end

  defp at(seconds), do: DateTime.add(~U[2026-12-20 10:00:00.000000Z], seconds, :second)

  defp tree_spec_generator do
    node_count_gen = StreamData.integer(1..8)

    StreamData.bind(node_count_gen, fn count ->
      parent_gens =
        for index <- 0..(count - 1) do
          if index == 0 do
            StreamData.constant(nil)
          else
            StreamData.one_of([
              StreamData.constant(nil),
              StreamData.integer(0..(index - 1))
            ])
          end
        end

      run_spec =
        StreamData.fixed_map(%{
          timestamp: StreamData.integer(0..4),
          execution_count: StreamData.integer(0..3)
        })

      node_spec =
        StreamData.fixed_map(%{
          runs: StreamData.list_of(run_spec, max_length: 3),
          legacy_executions: StreamData.integer(0..2)
        })

      StreamData.tuple({
        StreamData.fixed_list(parent_gens),
        StreamData.fixed_list(List.duplicate(node_spec, count))
      })
    end)
  end

  defp oracle_summary(root_id, tasks, runs, executions) do
    subtree_ids = reachable_subtree_ids(root_id, tasks)
    subtree_runs = Enum.filter(runs, &MapSet.member?(subtree_ids, &1.task_id))
    subtree_executions = Enum.filter(executions, &MapSet.member?(subtree_ids, &1.task_id))

    latest_run =
      case subtree_runs do
        [] ->
          nil

        present ->
          latest =
            Enum.max_by(present, fn run ->
              {DateTime.to_unix(run.updated_at, :microsecond), run.id}
            end)

          %{task_id: latest.task_id, task_run_id: latest.id}
      end

    %{
      total_runs: length(subtree_runs),
      total_executions: length(subtree_executions),
      latest_run: latest_run
    }
  end

  defp reachable_subtree_ids(root_id, tasks) do
    children_by_parent = Enum.group_by(tasks, & &1.parent_id, & &1.id)
    collect_subtree([root_id], children_by_parent, MapSet.new())
  end

  defp collect_subtree([], _children_by_parent, visited), do: visited

  defp collect_subtree([id | rest], children_by_parent, visited) do
    if MapSet.member?(visited, id) do
      collect_subtree(rest, children_by_parent, visited)
    else
      children = Map.get(children_by_parent, id, [])
      collect_subtree(children ++ rest, children_by_parent, MapSet.put(visited, id))
    end
  end

  test "matches in-memory oracle across generated trees, runs, ties, and legacy executions",
       ctx do
    check all({parents, node_specs} <- tree_spec_generator(), max_runs: 25) do
      {:ok, run_project} =
        Projects.insert(ctx.user.id, %{name: "Oracle #{System.unique_integer([:positive])}"})

      {:ok, run_workflow} = Workflows.insert(ctx.user.id, run_project.id, %{name: "Flow"})

      {tasks, runs, executions} =
        parents
        |> Enum.zip(node_specs)
        |> Enum.reduce({[], [], []}, fn {parent_index, spec}, {acc_tasks, acc_runs, acc_execs} ->
          parent_id = if is_integer(parent_index), do: Enum.at(acc_tasks, parent_index).id
          task = create_task(ctx.user, run_project, %{parent_id: parent_id})

          {node_runs, node_execs} =
            Enum.reduce(spec.runs, {[], []}, fn run_spec, {r_acc, e_acc} ->
              run = create_run(ctx.user, run_project, task, at(run_spec.timestamp))

              run_execs =
                for offset <- 1..run_spec.execution_count//1 do
                  create_execution(
                    ctx.user,
                    run_project,
                    run_workflow,
                    task,
                    run.id,
                    at(run_spec.timestamp + offset)
                  )
                end

              {[run | r_acc], run_execs ++ e_acc}
            end)

          legacy_execs =
            for offset <- 1..spec.legacy_executions//1 do
              create_execution(
                ctx.user,
                run_project,
                run_workflow,
                task,
                nil,
                at(100 + offset)
              )
            end

          {acc_tasks ++ [task], acc_runs ++ node_runs, acc_execs ++ node_execs ++ legacy_execs}
        end)

      for task <- tasks do
        expected = oracle_summary(task.id, tasks, runs, executions)

        assert {:ok, actual} = TaskRuns.subtree_execution_summary(ctx.user.id, task.id)
        assert actual == expected
      end
    end
  end

  test "handles empty tasks and legacy-only executions accurately", ctx do
    empty_task = create_task(ctx.user, ctx.project)

    assert {:ok, %{total_runs: 0, total_executions: 0, latest_run: nil}} =
             TaskRuns.subtree_execution_summary(ctx.user.id, empty_task.id)

    legacy_task = create_task(ctx.user, ctx.project)
    create_execution(ctx.user, ctx.project, ctx.workflow, legacy_task, nil, at(1))
    create_execution(ctx.user, ctx.project, ctx.workflow, legacy_task, nil, at(2))

    assert {:ok, %{total_runs: 0, total_executions: 2, latest_run: nil}} =
             TaskRuns.subtree_execution_summary(ctx.user.id, legacy_task.id)
  end

  test "breaks latest run timestamp ties deterministically by task_run_id descending", ctx do
    root = create_task(ctx.user, ctx.project)
    child = create_task(ctx.user, ctx.project, %{parent_id: root.id})

    first = create_run(ctx.user, ctx.project, root, at(5))
    second = create_run(ctx.user, ctx.project, child, at(5))

    winner = Enum.max_by([first, second], & &1.id)

    assert {:ok, summary} = TaskRuns.subtree_execution_summary(ctx.user.id, root.id)
    assert summary.total_runs == 2
    assert summary.latest_run == %{task_id: winner.task_id, task_run_id: winner.id}
  end

  test "rejects cross-user, nonexistent, and invalid task ids", ctx do
    task = create_task(ctx.user, ctx.project)
    stranger = create_user()

    assert {:error, :not_found} = TaskRuns.subtree_execution_summary(stranger.id, task.id)

    assert {:error, :not_found} =
             TaskRuns.subtree_execution_summary(ctx.user.id, Ecto.UUID.generate())

    assert {:error, :not_found} = TaskRuns.subtree_execution_summary(ctx.user.id, "not-a-uuid")
  end

  test "uses a constant single SQL query regardless of subtree width or history size", ctx do
    measure_statements = fn width, runs_per_task, execs_per_run ->
      root = create_task(ctx.user, ctx.project)

      for i <- 1..width do
        child = create_task(ctx.user, ctx.project, %{parent_id: root.id})
        grandchild = create_task(ctx.user, ctx.project, %{parent_id: child.id})

        for r <- 1..runs_per_task do
          run = create_run(ctx.user, ctx.project, grandchild, at(i * 10 + r))

          for e <- 1..execs_per_run do
            exec =
              create_execution(ctx.user, ctx.project, ctx.workflow, grandchild, run.id, at(e))

            SessionLogs.insert(ctx.user.id, %{
              step_execution_id: exec.id,
              content:
                Jason.encode!(%{
                  "v" => 1,
                  "event_id" => "evt-#{i}-#{r}-#{e}",
                  "stream_id" => "s1",
                  "sequence" => e,
                  "timestamp" => "2026-12-20T10:00:00Z",
                  "type" => "text",
                  "semantics" => "final",
                  "payload" => %{"text" => "log"}
                }),
              format: "harness",
              logical_key: "harness:evt-#{i}-#{r}-#{e}"
            })
          end
        end
      end

      {{:ok, _summary}, statements} =
        QueryCounter.capture(fn ->
          TaskRuns.subtree_execution_summary(ctx.user.id, root.id)
        end)

      length(statements)
    end

    small = measure_statements.(1, 1, 1)
    large = measure_statements.(10, 2, 3)

    assert small == 1
    assert large == small
  end
end
