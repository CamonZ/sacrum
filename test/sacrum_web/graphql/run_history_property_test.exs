defmodule SacrumWeb.Graphql.RunHistoryPropertyTest do
  @moduledoc """
  Pages histories through GraphQL while other writers insert and change rows.

  The oracle is a plain list of what was written. It orders rows by insertion
  time and ID, and numbers attempts by folding over that order. Insertion times
  collide on purpose. See `formal/RunHistory.tla` for the exhaustive model.
  """
  use SacrumWeb.ConnCase, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Sacrum.Accounts
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias SacrumWeb.Graphql.Schema

  @base ~U[2026-12-01 12:00:00.000000Z]
  @statuses ~w(completed failed failed cancelled in_progress)

  setup do
    user = Fixtures.create_user()
    project = Fixtures.create_project(user)
    workflow = Fixtures.create_workflow(user, project)
    Fixtures.create_step(user, workflow, %{})
    task = Fixtures.create_task(user, project, workflow)

    %{user: user, other: Fixtures.create_user(), project: project, workflow: workflow, task: task}
  end

  property "run pages survive concurrent writes and converge after a reconnect", ctx do
    check all(
            initial <- list_of(integer(0..3), min_length: 1, max_length: 5),
            commands <- list_of(command(), max_length: 12),
            limit <- integer(1..3),
            max_runs: 60
          ) do
      Repo.delete_all(TaskRun)
      rows = Enum.map(initial, &insert_run(ctx, &1))

      {rows, received, cursor} =
        Enum.reduce(commands, {rows, [], :start}, fn command, {rows, received, cursor} ->
          case command do
            {:insert, second} ->
              {[insert_run(ctx, second) | rows], received, cursor}

            {:change, index} ->
              run = Enum.at(rows, rem(index, length(rows)))
              {:ok, _} = Accounts.TaskRuns.update(run, %{outcome_kind: "changed-#{index}"})
              {rows, received, cursor}

            :lose_response ->
              read_runs(ctx, cursor, limit)
              {rows, received, cursor}

            :read ->
              {entries, next} = read_runs(ctx, cursor, limit)
              {rows, received ++ entries, next}
          end
        end)

      received = Enum.map(received ++ drain(ctx, cursor, limit), & &1["id"])

      assert received == Enum.uniq(received)
      assert Enum.take(Enum.reverse(rows), length(initial)) |> ids() |> Kernel.--(received) == []
      assert received == Enum.filter(newest_first(rows), &(&1 in received))

      reloaded = drain(ctx, :start, limit)
      assert Enum.map(reloaded, & &1["id"]) == newest_first(rows)

      stored = Map.new(Repo.all(from r in TaskRun, select: {r.id, r.outcome_kind}))
      assert Map.new(reloaded, &{&1["id"], &1["outcomeKind"]}) == stored
    end
  end

  property "attempts match a fold over the run, before and after its steps are deleted", ctx do
    check all(
            history <-
              list_of({integer(0..2), member_of(@statuses), integer(0..1)}, max_length: 9),
            deleted <- integer(0..2),
            limit <- integer(1..4),
            max_runs: 60
          ) do
      steps =
        for index <- 0..2, do: Fixtures.create_step(ctx.user, ctx.workflow, %{name: "s#{index}"})

      run = Fixtures.create_task_run(ctx.user, ctx.task, %{status: :completed})
      foreign_run = Fixtures.create_task_run(ctx.user, ctx.task, %{status: :completed})

      rows =
        history
        |> Enum.scan({nil, nil, nil, 0}, fn {step, status, gap}, {_, _, _, second} ->
          {step, status, nil, second + gap}
        end)
        |> Enum.map(fn {index, status, _, second} ->
          step = Enum.at(steps, index)
          insert_execution(ctx, foreign_run, step, "failed", second)
          {second, insert_execution(ctx, run, step, status, second), index, status}
        end)

      expected = rows |> Enum.sort() |> number() |> Enum.reverse()

      assert read_attempts(ctx, run, nil, limit) == expected

      {:ok, _} = steps |> Enum.at(deleted) |> Accounts.WorkflowSteps.delete()
      assert read_attempts(ctx, run, nil, limit) == expected

      Repo.delete_all(TaskRun)
      Enum.each(List.delete_at(steps, deleted), &Accounts.WorkflowSteps.delete/1)
    end
  end

  test "a run tree holds the root and its descendants, and other accounts see nothing", ctx do
    root = insert_run(ctx, 0)
    child = insert_run(ctx, 1, %{parent_task_run_id: root.id, root_task_run_id: root.id})
    grandchild = insert_run(ctx, 2, %{parent_task_run_id: child.id, root_task_run_id: root.id})
    unrelated = insert_run(ctx, 3)

    tree = ~s(rootTaskRunId: "#{root.id}")
    assert {entries, nil} = read_runs(ctx, :start, 10, tree)
    assert Enum.map(entries, & &1["id"]) == [grandchild.id, child.id, root.id]

    assert {[%{"id" => id}], nil} =
             read_runs(ctx, :start, 10, ~s(rootTaskRunId: "#{unrelated.id}"))

    assert id == unrelated.id

    assert %{data: %{"taskRunTimeline" => nil}, errors: [_]} =
             graphql(ctx.other, timeline(ctx, :start, 10, tree))

    other_project = Fixtures.create_project(ctx.other)

    assert %{data: %{"taskRunTimeline" => %{"entries" => []}}} =
             graphql(ctx.other, timeline(%{ctx | project: other_project}, :start, 10, tree))
  end

  test "limits and cursors from other queries are rejected with stable codes", ctx do
    run = insert_run(ctx, 0)
    step = Fixtures.create_step(ctx.user, ctx.workflow, %{})
    for second <- 0..1, do: insert_execution(ctx, run, step, "completed", second)
    {_entries, cursor} = read_executions(ctx, run, nil, 1)

    for {cursor, limit, code} <- [
          {:start, 0, "invalid_limit"},
          {:start, 201, "invalid_limit"},
          {"nonsense", 1, "invalid_cursor"},
          {cursor, 1, "invalid_cursor"}
        ] do
      assert %{errors: [%{code: ^code}]} = graphql(ctx.user, timeline(ctx, cursor, limit, ""))
    end
  end

  defp command do
    frequency([
      {4, constant(:read)},
      {3, tuple({constant(:insert), integer(0..3)})},
      {3, tuple({constant(:change), integer(0..9)})},
      {1, constant(:lose_response)}
    ])
  end

  defp insert_run(ctx, second, attrs \\ %{}) do
    run = Fixtures.create_task_run(ctx.user, ctx.task, Map.put(attrs, :status, :completed))
    at(TaskRun, run, second)
  end

  defp insert_execution(ctx, run, step, status, second) do
    execution =
      Fixtures.create_step_execution(ctx.user, ctx.task, ctx.workflow, step, %{
        "task_run_id" => run.id,
        "status" => status
      })

    at(StepExecution, execution, second).id
  end

  defp at(schema, row, second) do
    inserted_at = DateTime.add(@base, second)
    Repo.update_all(from(r in schema, where: r.id == ^row.id), set: [inserted_at: inserted_at])
    %{row | inserted_at: inserted_at}
  end

  defp ids(runs), do: Enum.map(runs, & &1.id)

  defp newest_first(runs) do
    runs
    |> Enum.sort_by(&{DateTime.to_unix(&1.inserted_at), &1.id}, :desc)
    |> ids()
  end

  defp number(rows) do
    rows
    |> Enum.scan(nil, fn
      {_, id, step, status}, {previous_id, step, "failed", attempt, _} ->
        {id, step, status, attempt + 1, previous_id}

      {_, id, step, status}, _previous ->
        {id, step, status, 1, nil}
    end)
    |> Enum.map(fn {id, _step, _status, attempt, retry_of} -> {id, attempt, retry_of} end)
  end

  defp read_attempts(ctx, run, cursor, limit) do
    {entries, next} = read_executions(ctx, run, cursor, limit)
    page = Enum.map(entries, &{&1["id"], &1["attempt"], &1["retryOfExecutionId"]})
    if next, do: page ++ read_attempts(ctx, run, next, limit), else: page
  end

  defp read_executions(ctx, run, cursor, limit) do
    assert %{data: %{"taskRunExecutions" => page}} =
             graphql(ctx.user, """
             { taskRunExecutions(taskRunId: "#{run.id}", limit: #{limit} #{before(cursor)}) {
               nextCursor entries { id attempt retryOfExecutionId }
             } }
             """)

    {page["entries"], page["nextCursor"]}
  end

  defp drain(_ctx, nil, _limit), do: []

  defp drain(ctx, cursor, limit) do
    {entries, next} = read_runs(ctx, cursor, limit)
    entries ++ drain(ctx, next, limit)
  end

  # A nil cursor means the pass already reached the oldest run.
  defp read_runs(ctx, cursor, limit, filter \\ "")
  defp read_runs(_ctx, nil, _limit, _filter), do: {[], nil}

  defp read_runs(ctx, cursor, limit, filter) do
    assert %{data: %{"taskRunTimeline" => page}} =
             graphql(ctx.user, timeline(ctx, cursor, limit, filter))

    assert page["hasMore"] == is_binary(page["nextCursor"])
    {page["entries"], page["nextCursor"]}
  end

  defp timeline(ctx, cursor, limit, filter) do
    """
    { taskRunTimeline(projectId: "#{ctx.project.id}", limit: #{limit} #{before(cursor)} #{filter}) {
      hasMore nextCursor entries { id outcomeKind }
    } }
    """
  end

  defp before(cursor) when is_binary(cursor), do: ~s(beforeCursor: "#{cursor}")
  defp before(_none), do: ""

  defp graphql(user, query) do
    {:ok, result} = Absinthe.run(query, Schema, context: %{current_user: user})
    result
  end
end
