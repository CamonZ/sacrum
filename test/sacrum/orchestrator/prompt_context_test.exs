defmodule Sacrum.Orchestrator.PromptContextTest do
  use Sacrum.DataCase, async: true

  import Sacrum.OrchestratorFixtures

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{PromptContext, PromptRenderer}
  alias Sacrum.QueryCounter

  test "one scoped query matches the in-memory identity projection for every tenant and run" do
    scopes = create_scopes()
    links = create_links(scopes)
    all_ids = [Ecto.UUID.generate() | Enum.map(scopes, & &1.execution.id)]

    for scope <- Enum.uniq_by(scopes, & &1.run.id), ids <- [[], Enum.reverse(all_ids)] do
      history = Enum.map(ids, &%{id: &1})

      {context, [statement]} =
        QueryCounter.capture(fn ->
          PromptContext.build_context(scope.task, %{history: history}, nil, scope.run)
        end)

      assert context["artifacts"] == expected_namespaces(scope, ids, scopes, links)
      assert String.contains?(statement, "step_executions") == (ids != [])
      refute statement =~ ~s("body")
      refute inspect(context) =~ "private artifact body"
    end

    first = hd(scopes)
    foreign = List.last(scopes)
    base = Map.take(expected_namespaces(first, [], scopes, links), ["project", "task"])
    assert PromptContext.build_context(first.task, %{}, nil)["artifacts"] == base

    assert PromptContext.build_context(
             first.task,
             %{history: [%{id: foreign.execution.id}]},
             nil,
             foreign.run
           )["artifacts"] ==
             Map.merge(base, %{"task_run" => %{}, "step_execution" => %{"history" => []}})
  end

  test "Liquid bracket access resolves a hyphenated task artifact" do
    user = create_user()
    project = create_project(user)
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Bracket access"})
    link = create_link(user, project, "task", task.id, "build-output")
    context = PromptContext.build_context(task, %{}, nil)

    assert PromptRenderer.render(~s|{{ artifacts["task"]["build-output"].id }}|, context) ==
             {:ok, link.artifact_id}
  end

  defp create_scopes do
    for user <- [create_user(), create_user()],
        project <- [create_project(user), create_project(user)],
        {workflow, [step]} = linear_workflow_fixture(user, project, [%{}]),
        task <- [create_task(user, project, workflow), create_task(user, project, workflow)],
        run <- [
          create_task_run(user, task, %{status: :completed}),
          create_task_run(user, task, %{status: :completed})
        ],
        _attempt <- 1..2 do
      execution =
        create_step_execution(user, task, workflow, step, %{
          "task_run_id" => run.id,
          "status" => "completed"
        })

      %{user: user, project: project, task: task, run: run, execution: execution}
    end
  end

  defp create_links(scopes) do
    subjects =
      for scope <- scopes,
          {type, subject} <- [
            {"project", scope.project},
            {"task", scope.task},
            {"task_run", scope.run},
            {"step_execution", scope.execution}
          ],
          do: {scope.user, scope.project, type, subject.id}

    for {user, project, type, id} <- Enum.uniq(subjects),
        name <- ["build-output", nil],
        do: create_link(user, project, type, id, name)
  end

  defp create_link(user, project, type, id, name) do
    {:ok, %{link: link}} =
      Accounts.Artifacts.create_and_link(
        user.id,
        project.id,
        %{filename: "result.json", body: "private artifact body"},
        %{subject_type: type, subject_id: id, logical_name: name}
      )

    link
  end

  defp expected_namespaces(scope, ids, scopes, links) do
    visible =
      Enum.filter(links, &(&1.user_id == scope.user.id and &1.project_id == scope.project.id))

    run_ids = for other <- scopes, other.run.id == scope.run.id, do: other.execution.id

    history =
      for id <- ids do
        if id in run_ids, do: namespace(visible, "step_execution", id), else: %{}
      end

    %{
      "project" => namespace(visible, "project", scope.project.id),
      "task" => namespace(visible, "task", scope.task.id),
      "task_run" => namespace(visible, "task_run", scope.run.id),
      "step_execution" => %{"history" => history}
    }
  end

  defp namespace(links, type, id) do
    for link <- links,
        link.subject_type == type,
        link.subject_id == id,
        link.logical_name,
        into: %{},
        do: {link.logical_name, %{"id" => link.artifact_id}}
  end
end
