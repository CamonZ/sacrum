defmodule SacrumWeb.Graphql.TaskSubtreeExecutionSummaryTest do
  use SacrumWeb.ConnCase, async: true

  import Ecto.Query

  alias Sacrum.Accounts
  alias Sacrum.QueryCounter
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.TaskRun

  @summary_query """
  query TaskSubtreeExecutionSummary($taskId: Uuid4!) {
    taskSubtreeExecutionSummary(taskId: $taskId) {
      totalRuns
      totalExecutions
      latestRun {
        taskId
        taskRunId
      }
    }
  }
  """

  setup %{conn: conn} do
    user = create_user()
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Summary API"})
    {:ok, workflow} = Accounts.Workflows.insert(user.id, project.id, %{name: "Delivery"})

    %{conn: conn, user: user, project: project, workflow: workflow}
  end

  defp query_summary(conn, user, task_id) do
    conn
    |> authenticate(user)
    |> post("/graphql", %{"query" => @summary_query, "variables" => %{"taskId" => task_id}})
    |> json_response(200)
  end

  defp create_run(ctx, task, seconds) do
    {:ok, run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, task.id, %{status: :completed})

    at = DateTime.add(~U[2026-12-20 10:00:00.000000Z], seconds, :second)
    Repo.update_all(where(TaskRun, [tr], tr.id == ^run.id), set: [updated_at: at])
    Repo.get!(TaskRun, run.id)
  end

  defp create_execution(ctx, task, task_run_id) do
    {:ok, execution} =
      Accounts.StepExecutions.insert(ctx.user.id, %{
        task_id: task.id,
        project_id: ctx.project.id,
        workflow_id: ctx.workflow.id,
        task_run_id: task_run_id,
        step_name: "step",
        step_type: :llm_inference,
        status: "completed"
      })

    execution
  end

  test "returns zero counts and null latestRun for an empty task", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Empty"})

    assert %{
             "data" => %{
               "taskSubtreeExecutionSummary" => %{
                 "totalRuns" => 0,
                 "totalExecutions" => 0,
                 "latestRun" => nil
               }
             }
           } = query_summary(ctx.conn, ctx.user, task.id)
  end

  test "aggregates subtree runs, executions, legacy executions, and latest descendant run", ctx do
    {:ok, root} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Epic"})

    {:ok, child} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Ticket", parent_id: root.id})

    {:ok, grandchild} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Task", parent_id: child.id})

    {:ok, outside} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Sibling"})

    root_run = create_run(ctx, root, 1)
    grandchild_run = create_run(ctx, grandchild, 5)
    outside_run = create_run(ctx, outside, 10)

    create_execution(ctx, root, root_run.id)
    create_execution(ctx, grandchild, grandchild_run.id)
    create_execution(ctx, grandchild, grandchild_run.id)
    create_execution(ctx, child, nil)
    create_execution(ctx, outside, outside_run.id)

    assert %{
             "data" => %{
               "taskSubtreeExecutionSummary" => %{
                 "totalRuns" => 2,
                 "totalExecutions" => 4,
                 "latestRun" => %{
                   "taskId" => latest_task_id,
                   "taskRunId" => latest_run_id
                 }
               }
             }
           } = query_summary(ctx.conn, ctx.user, root.id)

    assert latest_task_id == grandchild.id
    assert latest_run_id == grandchild_run.id
  end

  test "rejects cross-user, nonexistent, and unauthenticated requests", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Owned"})
    suffix = System.unique_integer([:positive])

    stranger =
      create_user(%{email: "stranger-#{suffix}@example.com", username: "stranger#{suffix}"})

    cross_user = query_summary(ctx.conn, stranger, task.id)
    assert cross_user["data"]["taskSubtreeExecutionSummary"] == nil
    assert [%{"message" => "not_found"}] = cross_user["errors"]

    missing = query_summary(ctx.conn, ctx.user, Ecto.UUID.generate())
    assert missing["data"]["taskSubtreeExecutionSummary"] == nil
    assert [%{"message" => "not_found"}] = missing["errors"]

    unauth_conn =
      post(ctx.conn, "/graphql", %{
        "query" => @summary_query,
        "variables" => %{"taskId" => task.id}
      })

    assert unauth_conn.status == 401
  end

  test "keeps GraphQL SQL statement count constant as subtree grows", ctx do
    measure = fn child_count ->
      {:ok, root} =
        Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Root #{child_count}"})

      for i <- 1..child_count do
        {:ok, child} =
          Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
            title: "Child #{i}",
            parent_id: root.id
          })

        run = create_run(ctx, child, i)
        create_execution(ctx, child, run.id)
      end

      {_response, statements} =
        QueryCounter.capture(fn ->
          query_summary(ctx.conn, ctx.user, root.id)
        end)

      length(statements)
    end

    assert measure.(1) == measure.(12)
  end
end
