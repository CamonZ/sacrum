defmodule SacrumWeb.Graphql.RunArtifactLinksBatchTest do
  @moduledoc """
  `TaskRun.artifactLinks` returns the links of the run and of all its executions,
  newest first, with one link query for any number of runs.

  The oracle is the list of links as they were written. It never reads links back.
  Link times collide on purpose. See `formal/RunArtifactLinks.lean` for the proof.
  """
  use SacrumWeb.ConnCase, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Sacrum.Accounts
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.QueryCounter
  alias Sacrum.Repo
  alias Sacrum.Repo.ArtifactLinks
  alias Sacrum.Repo.Schemas.{Artifact, ArtifactLink}
  alias SacrumWeb.Graphql.Schema

  @base ~U[2026-12-01 12:00:00.000000Z]
  @links "id artifactLinks { id artifactId subjectType subjectId logicalName }"
  @attempts 3
  @artifacts 3

  setup do
    owner = account()
    %{owner: owner, sibling: project(owner.user), foreign: account()}
  end

  property "batched links equal the written links and individual reads", ctx do
    check all(
            runs <- list_of(list_of(attachment(), max_length: 5), max_length: 5),
            revisions <- list_of(integer(0..(@artifacts - 1)), max_length: 3),
            max_runs: 40
          ) do
      task = task(ctx.owner)
      artifacts = artifacts(ctx.owner)
      expected = Map.new(runs, &create_run(ctx, task, artifacts, &1))

      for index <- revisions do
        artifact = Enum.at(artifacts, index)
        {:ok, _} = Accounts.Artifacts.update(ctx.owner.user.id, artifact.id, %{body: unique()})
      end

      {actual, statements} =
        QueryCounter.capture_with_tasks(fn -> read_task_runs(ctx.owner, task) end)

      assert actual == expected
      assert link_queries(statements) == min(length(runs), 1)

      for {run_id, links} <- expected do
        assert read_runs(ctx.owner, [run_id]) == %{run_id => links}
      end
    end
  end

  test "taskRuns and activeRuns use as many queries for many runs as for one" do
    count = fn runs ->
      owner = account()
      task = task(owner)
      artifacts = artifacts(owner)
      attachments = [{:run, 0, 0}, {{:execution, 0}, 1, 1}, {{:execution, 2}, 2, 2}]

      expected =
        Map.new(1..runs, fn _ -> create_run(%{owner: owner}, task, artifacts, attachments) end)

      active =
        Map.new(1..runs, fn _ ->
          create_run(%{owner: owner}, task(owner), artifacts, attachments, :executing)
        end)

      {result, task_statements} =
        QueryCounter.capture_with_tasks(fn -> read_task_runs(owner, task) end)

      assert result == expected

      {result, active_statements} =
        QueryCounter.capture_with_tasks(fn ->
          read(owner, ~s|{ activeRuns(projectId: "#{owner.project.id}") { #{@links} } }|)
        end)

      assert result == active

      assert link_queries(task_statements) == 1
      assert link_queries(active_statements) == 1
      {length(task_statements), length(active_statements)}
    end

    assert count.(1) == count.(8)
  end

  test "each history page adds one link query, whatever the page size", ctx do
    task = task(ctx.owner)
    artifacts = artifacts(ctx.owner)

    expected =
      Map.new(0..6, fn second ->
        create_run(ctx, task, artifacts, [{:run, 0, second}, {{:execution, 1}, 1, second}])
      end)

    for limit <- [1, 3, 7] do
      {pages, statements} =
        QueryCounter.capture_with_tasks(fn -> read_pages(ctx.owner, limit, nil) end)

      assert Enum.reduce(pages, %{}, &Map.merge/2) == expected
      assert length(pages) == ceil(map_size(expected) / limit)
      assert link_queries(statements) == length(pages)
    end
  end

  test "one batch spans projects of the same account", ctx do
    expected =
      for scope <- [:owner, :sibling], into: %{} do
        owner = Map.fetch!(ctx, scope)

        create_run(%{owner: owner}, task(owner), artifacts(owner), [
          {:run, 0, 0},
          {{:execution, 0}, 1, 1}
        ])
      end

    {actual, statements} =
      QueryCounter.capture_with_tasks(fn -> read_runs(ctx.owner, Map.keys(expected)) end)

    assert actual == expected
    assert link_queries(statements) == 1
  end

  test "a link still names an artifact whose original revision stays readable", ctx do
    task = task(ctx.owner)
    artifacts = [artifact | _] = artifacts(ctx.owner)
    {run_id, [link]} = create_run(ctx, task, artifacts, [{:run, 0, 0}])

    {:ok, _} = Accounts.Artifacts.update(ctx.owner.user.id, artifact.id, %{body: "rewritten"})

    assert %{^run_id => [^link]} = read_task_runs(ctx.owner, task)

    for {revision, body} <- [{1, artifact.body}, {2, "rewritten"}] do
      query =
        ~s|{ artifactRevision(artifactId: "#{link["artifactId"]}", revision: #{revision}) { body } }|

      assert graphql(ctx.owner, query) == %{"artifactRevision" => %{"body" => body}}
    end
  end

  test "another account cannot read links, even for a run it already holds", ctx do
    task = task(ctx.owner)
    foreign_task = task(ctx.foreign)

    {run_id, [link]} =
      create_run(ctx, task, artifacts(ctx.owner), [{:run, 0, 0}])

    {foreign_run_id, [_]} =
      create_run(%{owner: ctx.foreign}, foreign_task, artifacts(ctx.foreign), [{:run, 0, 0}])

    insert_mismatched(ctx.owner.user, ctx.foreign.project, "task_run", foreign_run_id)

    assert %{^run_id => [%{id: id}]} =
             links = Accounts.Artifacts.run_links(ctx.owner.user.id, [run_id, foreign_run_id])

    assert id == link["id"]
    assert map_size(links) == 1

    query = ~s|{ taskRuns(taskId: "#{task.id}") { #{@links} } }|

    assert %{"data" => %{"taskRuns" => [%{"artifactLinks" => [^link]}]}} =
             post_graphql(ctx.conn, ctx.owner, query)

    assert %{"data" => %{"taskRuns" => nil}, "errors" => [_]} =
             post_graphql(ctx.conn, ctx.foreign, query)
  end

  # Links of the ticket, another project and another account must never appear.
  defp attachment do
    subject =
      frequency([
        {3, constant(:run)},
        {4, tuple({constant(:execution), integer(0..(@attempts - 1))})},
        {1, member_of([:ticket, :sibling, :foreign])}
      ])

    tuple({subject, integer(0..(@artifacts - 1)), integer(0..2)})
  end

  defp account do
    user = Fixtures.create_user()
    project(user)
  end

  defp project(user) do
    project = Fixtures.create_project(user)
    workflow = Fixtures.create_workflow(user, project)
    step = Fixtures.create_step(user, workflow, %{})
    %{user: user, project: project, workflow: workflow, step: step}
  end

  defp task(scope), do: Fixtures.create_task(scope.user, scope.project, scope.workflow)

  defp artifacts(scope) do
    for _ <- 1..@artifacts do
      {:ok, artifact} =
        Repo.Artifacts.insert(scope.user.id, scope.project.id, %{
          filename: "out.txt",
          body: unique()
        })

      artifact
    end
  end

  defp create_run(ctx, task, artifacts, attachments, status \\ :completed) do
    %{user: user, workflow: workflow, step: step} = ctx.owner
    run = Fixtures.create_task_run(user, task, %{status: status})

    executions =
      for _ <- 1..@attempts do
        Fixtures.create_step_execution(user, task, workflow, step, %{"task_run_id" => run.id})
      end

    links =
      attachments
      |> Enum.flat_map(&attach(ctx, task, run, executions, artifacts, &1))
      |> Enum.sort(:desc)
      |> Enum.map(fn {_second, _id, wire} -> wire end)

    {run.id, links}
  end

  defp attach(ctx, task, run, executions, artifacts, {subject, index, second}) do
    case subject do
      :run ->
        [link(ctx.owner, Enum.at(artifacts, index), "task_run", run.id, second)]

      {:execution, attempt} ->
        execution = Enum.at(executions, attempt)
        artifact = Enum.at(artifacts, index)
        [link(ctx.owner, artifact, "step_execution", execution.id, second)]

      :ticket ->
        link(ctx.owner, Enum.at(artifacts, index), "task", task.id, second)
        []

      :sibling ->
        for {type, id} <- [{"task_run", run.id}, {"step_execution", hd(executions).id}],
            do: insert_mismatched(ctx.owner.user, ctx.sibling.project, type, id)

        []

      :foreign ->
        for {type, id} <- [{"task_run", run.id}, {"step_execution", hd(executions).id}],
            do: insert_mismatched(ctx.foreign.user, ctx.owner.project, type, id)

        []
    end
  end

  # The API rejects a subject outside the link's account or project, so these
  # rows are written directly. Each differs from the run in one of the two.
  defp insert_mismatched(user, project, type, subject_id) do
    scope = %{user_id: user.id, project_id: project.id}
    artifact = Repo.insert!(struct(%Artifact{filename: "out.txt", body: unique()}, scope))

    Repo.insert!(
      struct(
        %ArtifactLink{artifact_id: artifact.id, subject_type: type, subject_id: subject_id},
        scope
      )
    )
  end

  defp link(scope, artifact, type, subject_id, second) do
    name = if rem(second, 2) == 0, do: unique()

    {:ok, %{id: id}} =
      ArtifactLinks.insert(scope.user.id, scope.project.id, artifact.id, %{
        subject_type: type,
        subject_id: subject_id,
        logical_name: name
      })

    Repo.update_all(from(l in ArtifactLink, where: l.id == ^id),
      set: [inserted_at: DateTime.add(@base, second)]
    )

    {second, id,
     %{
       "id" => id,
       "artifactId" => artifact.id,
       "subjectType" => type,
       "subjectId" => subject_id,
       "logicalName" => name
     }}
  end

  defp unique, do: "value-#{System.unique_integer([:positive])}"

  defp read_task_runs(scope, task),
    do: read(scope, ~s|{ taskRuns(taskId: "#{task.id}") { #{@links} } }|)

  defp read_runs(scope, run_ids) do
    fields =
      for {id, index} <- Enum.with_index(run_ids),
          do: ~s|r#{index}: taskRun(id: "#{id}") { #{@links} } |

    read(scope, "{ #{fields} }")
  end

  defp read_pages(scope, limit, cursor) do
    before = if cursor, do: ~s|, beforeCursor: "#{cursor}"|, else: ""

    %{"taskRunTimeline" => page} =
      graphql(scope, """
      { taskRunTimeline(projectId: "#{scope.project.id}", limit: #{limit}#{before}) {
        nextCursor entries { id }
      } }
      """)

    runs = read_runs(scope, Enum.map(page["entries"], & &1["id"]))
    if next = page["nextCursor"], do: [runs | read_pages(scope, limit, next)], else: [runs]
  end

  defp read(scope, query) do
    scope
    |> graphql(query)
    |> Map.values()
    |> List.flatten()
    |> Map.new(&{&1["id"], &1["artifactLinks"]})
  end

  defp graphql(scope, query) do
    assert {:ok, %{data: data} = result} =
             Absinthe.run(query, Schema, context: %{current_user: scope.user})

    refute result[:errors]
    data
  end

  defp post_graphql(conn, scope, query) do
    conn
    |> authenticate(scope.user)
    |> post("/graphql", %{query: query})
    |> json_response(200)
  end

  defp link_queries(statements), do: Enum.count(statements, &(&1 =~ ~s|FROM "artifact_links"|))
end
