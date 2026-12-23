defmodule SacrumWeb.Graphql.TaskRunLogHistoryTest do
  use SacrumWeb.ConnCase, async: false

  import Ecto.Query

  alias Sacrum.Accounts
  alias Sacrum.QueryCounter
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{SessionLog, StepExecution}

  defp graphql_result(conn, user, query) do
    conn
    |> authenticate(user)
    |> post("/graphql", %{"query" => query})
    |> json_response(200)
  end

  defp setup_run(_context) do
    user = create_user()
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "GraphQL History Project"})
    {:ok, workflow} = Accounts.Workflows.insert(user.id, project.id, %{name: "GraphQL WF"})
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "GraphQL Run Task"})
    {:ok, run} = Accounts.TaskRuns.insert(user.id, project.id, task.id, %{status: :completed})

    %{user: user, project: project, workflow: workflow, task: task, run: run}
  end

  defp at(seconds), do: DateTime.add(~U[2026-12-01 12:00:00.000000Z], seconds, :second)

  defp create_execution(ctx, step_name, inserted_at, extra \\ %{}) do
    attrs =
      Map.merge(
        %{
          task_id: ctx.task.id,
          task_run_id: ctx.run.id,
          project_id: ctx.project.id,
          workflow_id: ctx.workflow.id,
          step_name: step_name,
          status: "completed"
        },
        extra
      )

    {:ok, exec} = Accounts.StepExecutions.insert(ctx.user.id, attrs)

    Repo.update_all(
      from(e in StepExecution, where: e.id == ^exec.id),
      set: [inserted_at: inserted_at, updated_at: inserted_at]
    )

    Repo.get!(StepExecution, exec.id)
  end

  defp insert_logs(ctx, exec, count, opts \\ []) do
    payload_size = Keyword.get(opts, :payload_size, 32)
    base_second = Keyword.get(opts, :base_second, 10)

    rows =
      for i <- 1..count do
        ts = at(base_second + i)
        event_id = "gql-#{exec.id}-#{System.unique_integer([:positive])}-#{i}"

        content =
          Jason.encode!(%{
            "schema_version" => 1,
            "event_id" => event_id,
            "stream_id" => "s1",
            "sequence" => i,
            "type" => "text",
            "semantics" => "final",
            "payload" => %{"text" => String.duplicate("x", payload_size)}
          })

        %{
          id: Ecto.UUID.generate(),
          content: content,
          format: "harness",
          logical_key: "harness:#{event_id}",
          item_started_at: ts,
          step_execution_id: exec.id,
          project_id: ctx.project.id,
          user_id: ctx.user.id,
          inserted_at: ts,
          updated_at: ts
        }
      end

    Repo.insert_all(SessionLog, rows)
    rows
  end

  describe "execution-first GraphQL history contract" do
    setup [:setup_run]

    test "resolves run, pages execution index including logless retries, and pages execution logs",
         ctx do
      exec1 = create_execution(ctx, "step_1", at(1))
      [l1, l2] = insert_logs(ctx, exec1, 2, base_second: 10)
      exec2 = create_execution(ctx, "step_1", at(2), %{status: "in_progress"})

      resolved =
        graphql_result(ctx.conn, ctx.user, """
        { resolveTaskRun(taskId: "#{ctx.task.id}") { id status } }
        """)

      assert resolved["errors"] == nil
      assert resolved["data"]["resolveTaskRun"]["id"] == ctx.run.id

      index1 =
        graphql_result(ctx.conn, ctx.user, """
        {
          taskRunExecutions(taskRunId: "#{ctx.run.id}", limit: 1) {
            taskRun { id status }
            hasMore
            nextCursor
            entries { id stepName stepType status hasLogs insertedAt }
          }
        }
        """)

      assert index1["errors"] == nil
      page1 = index1["data"]["taskRunExecutions"]
      assert page1["hasMore"] == true
      assert [latest_exec] = page1["entries"]
      assert latest_exec["id"] == exec2.id
      assert latest_exec["hasLogs"] == false

      empty_logs =
        graphql_result(ctx.conn, ctx.user, """
        {
          stepExecutionLogHistory(taskRunId: "#{ctx.run.id}", stepExecutionId: "#{exec2.id}") {
            stepExecution { id status hasLogs }
            hasMore
            nextCursor
            entries { id content contentBytes oversized }
          }
        }
        """)

      assert empty_logs["errors"] == nil
      assert empty_logs["data"]["stepExecutionLogHistory"]["stepExecution"]["id"] == exec2.id
      assert empty_logs["data"]["stepExecutionLogHistory"]["entries"] == []
      assert empty_logs["data"]["stepExecutionLogHistory"]["hasMore"] == false

      index2 =
        graphql_result(ctx.conn, ctx.user, """
        {
          taskRunExecutions(
            taskRunId: "#{ctx.run.id}"
            beforeCursor: "#{page1["nextCursor"]}"
            limit: 1
          ) {
            hasMore
            nextCursor
            entries { id hasLogs }
          }
        }
        """)

      assert index2["errors"] == nil
      assert index2["data"]["taskRunExecutions"]["hasMore"] == false

      assert [%{"id" => exec1_id, "hasLogs" => true}] =
               index2["data"]["taskRunExecutions"]["entries"]

      assert exec1_id == exec1.id

      exec1_logs =
        graphql_result(ctx.conn, ctx.user, """
        {
          stepExecutionLogHistory(
            taskRunId: "#{ctx.run.id}"
            stepExecutionId: "#{exec1.id}"
            limit: 1
          ) {
            hasMore
            nextCursor
            entries { id content contentBytes oversized }
          }
        }
        """)

      assert exec1_logs["errors"] == nil
      log_page1 = exec1_logs["data"]["stepExecutionLogHistory"]
      assert log_page1["hasMore"] == true
      assert [%{"id" => l2_id, "oversized" => false}] = log_page1["entries"]
      assert l2_id == l2.id

      exec1_logs2 =
        graphql_result(ctx.conn, ctx.user, """
        {
          stepExecutionLogHistory(
            taskRunId: "#{ctx.run.id}"
            stepExecutionId: "#{exec1.id}"
            beforeCursor: "#{log_page1["nextCursor"]}"
            limit: 1
          ) {
            hasMore
            nextCursor
            entries { id }
          }
        }
        """)

      assert exec1_logs2["errors"] == nil
      assert exec1_logs2["data"]["stepExecutionLogHistory"]["hasMore"] == false
      assert [%{"id" => l1_id}] = exec1_logs2["data"]["stepExecutionLogHistory"]["entries"]
      assert l1_id == l1.id

      direct =
        graphql_result(ctx.conn, ctx.user, """
        { taskRunExecution(taskRunId: "#{ctx.run.id}", stepExecutionId: "#{exec1.id}") { id hasLogs } }
        """)

      assert direct["errors"] == nil
      assert direct["data"]["taskRunExecution"] == %{"id" => exec1.id, "hasLogs" => true}
    end

    test "returns explicit oversized marker for logs exceeding the per-entry byte ceiling", ctx do
      exec = create_execution(ctx, "huge_step", at(1))
      [_small, huge] = insert_logs(ctx, exec, 2, payload_size: 600_000, base_second: 10)

      res =
        graphql_result(ctx.conn, ctx.user, """
        {
          stepExecutionLogHistory(
            taskRunId: "#{ctx.run.id}"
            stepExecutionId: "#{exec.id}"
            limit: 1
          ) {
            hasMore
            nextCursor
            entries { id content contentBytes oversized }
          }
        }
        """)

      assert res["errors"] == nil
      page = res["data"]["stepExecutionLogHistory"]
      assert page["hasMore"] == true
      assert is_binary(page["nextCursor"])

      assert [
               %{
                 "id" => huge_id,
                 "content" => nil,
                 "oversized" => true,
                 "contentBytes" => bytes
               }
             ] = page["entries"]

      assert huge_id == huge.id
      assert bytes > 512 * 1024
    end

    test "pages run-wide taskRunLogHistory newest-first with scalar execution context", ctx do
      exec1 = create_execution(ctx, "step_1", at(1))
      exec2 = create_execution(ctx, "step_2", at(2))
      [l1, l2] = insert_logs(ctx, exec1, 2, base_second: 10)
      [l3] = insert_logs(ctx, exec2, 1, base_second: 20)

      first =
        graphql_result(ctx.conn, ctx.user, """
        {
          taskRunLogHistory(taskRunId: "#{ctx.run.id}", limit: 2) {
            taskRun { id status }
            hasMore
            nextCursor
            entries {
              stepExecution { id stepName stepType status hasLogs insertedAt }
              sessionLog { id stepExecutionId content contentBytes oversized format logicalKey itemStartedAt insertedAt }
            }
          }
        }
        """)

      assert first["errors"] == nil
      page1 = first["data"]["taskRunLogHistory"]
      assert page1["taskRun"]["id"] == ctx.run.id
      assert page1["hasMore"] == true
      assert is_binary(page1["nextCursor"])
      assert Enum.map(page1["entries"], & &1["sessionLog"]["id"]) == [l3.id, l2.id]
      assert Enum.map(page1["entries"], & &1["stepExecution"]["stepName"]) == ["step_2", "step_1"]

      second =
        graphql_result(ctx.conn, ctx.user, """
        {
          taskRunLogHistory(
            taskRunId: "#{ctx.run.id}"
            beforeCursor: "#{page1["nextCursor"]}"
            limit: 2
          ) {
            hasMore
            nextCursor
            entries {
              stepExecution { id stepName }
              sessionLog { id }
            }
          }
        }
        """)

      assert second["errors"] == nil
      page2 = second["data"]["taskRunLogHistory"]
      assert page2["hasMore"] == false
      assert page2["nextCursor"] == nil
      assert Enum.map(page2["entries"], & &1["sessionLog"]["id"]) == [l1.id]
    end

    test "returns structured error codes for excessive limits and invalid cursors", ctx do
      exec = create_execution(ctx, "step_1", at(1))

      for query <- [
            ~s|{ taskRunLogHistory(taskRunId: "#{ctx.run.id}", limit: 500) { hasMore } }|,
            ~s|{ taskRunExecutions(taskRunId: "#{ctx.run.id}", limit: 500) { hasMore } }|,
            ~s|{ stepExecutionLogHistory(taskRunId: "#{ctx.run.id}", stepExecutionId: "#{exec.id}", limit: 500) { hasMore } }|
          ] do
        res = graphql_result(ctx.conn, ctx.user, query)
        assert [%{"code" => "invalid_limit"}] = res["errors"]
      end

      for query <- [
            ~s|{ taskRunLogHistory(taskRunId: "#{ctx.run.id}", beforeCursor: "bad") { hasMore } }|,
            ~s|{ taskRunExecutions(taskRunId: "#{ctx.run.id}", beforeCursor: "bad") { hasMore } }|,
            ~s|{ stepExecutionLogHistory(taskRunId: "#{ctx.run.id}", stepExecutionId: "#{exec.id}", beforeCursor: "bad") { hasMore } }|
          ] do
        res = graphql_result(ctx.conn, ctx.user, query)
        assert [%{"code" => "invalid_cursor"}] = res["errors"]
      end
    end

    test "denies cross-owner access", ctx do
      exec = create_execution(ctx, "owned", at(1))
      other = create_user(%{email: "stranger-log@example.com", username: "strangerlog"})

      for query <- [
            ~s|{ resolveTaskRun(taskId: "#{ctx.task.id}") { id } }|,
            ~s|{ taskRunExecutions(taskRunId: "#{ctx.run.id}") { hasMore } }|,
            ~s|{ taskRunExecution(taskRunId: "#{ctx.run.id}", stepExecutionId: "#{exec.id}") { id } }|,
            ~s|{ stepExecutionLogHistory(taskRunId: "#{ctx.run.id}", stepExecutionId: "#{exec.id}") { hasMore } }|,
            ~s|{ taskRunLogHistory(taskRunId: "#{ctx.run.id}") { hasMore } }|
          ] do
        res = graphql_result(ctx.conn, other, query)
        assert [%{"message" => _}] = res["errors"]
      end
    end
  end

  describe "legacy read protection and deduplication" do
    setup [:setup_run]

    test "taskRunTrace avoids duplicate session_logs queries when nested and flat logs are both selected",
         ctx do
      exec = create_execution(ctx, "step_1", at(1))
      _logs = insert_logs(ctx, exec, 3)

      {result, statements} =
        QueryCounter.capture(fn ->
          graphql_result(ctx.conn, ctx.user, """
          {
            taskRunTrace(rootTaskRunId: "#{ctx.run.id}") {
              rootTaskRunId
              stepExecutions { id sessionLogs { id content } }
              sessionLogs { id content }
            }
          }
          """)
        end)

      assert result["errors"] == nil

      log_selects =
        Enum.filter(statements, fn sql ->
          String.contains?(sql, "\"session_logs\"") and not String.contains?(sql, "count(")
        end)

      assert length(log_selects) == 1
    end

    test "rejects oversized legacy taskRunTrace (logs or large execution output), sessionLogs, and stepExecution.sessionLogs with history_read_limit_exceeded",
         ctx do
      previous = Application.get_env(:sacrum, :legacy_history_read_limits)

      Application.put_env(:sacrum, :legacy_history_read_limits,
        max_executions: 5,
        max_logs: 3,
        max_bytes: 5_000
      )

      on_exit(fn ->
        if previous == nil do
          Application.delete_env(:sacrum, :legacy_history_read_limits)
        else
          Application.put_env(:sacrum, :legacy_history_read_limits, previous)
        end
      end)

      exec = create_execution(ctx, "big_step", at(1))
      _logs = insert_logs(ctx, exec, 4)

      trace_res =
        graphql_result(ctx.conn, ctx.user, """
        { taskRunTrace(rootTaskRunId: "#{ctx.run.id}") { rootTaskRunId sessionLogs { id } } }
        """)

      assert trace_res["data"]["taskRunTrace"] == nil
      assert [%{"code" => "history_read_limit_exceeded"}] = trace_res["errors"]

      logs_res =
        graphql_result(ctx.conn, ctx.user, """
        { sessionLogs(stepExecutionId: "#{exec.id}") { id } }
        """)

      assert logs_res["data"]["sessionLogs"] == nil
      assert [%{"code" => "history_read_limit_exceeded"}] = logs_res["errors"]

      nested_res =
        graphql_result(ctx.conn, ctx.user, """
        { stepExecution(id: "#{exec.id}") { id sessionLogs { id } } }
        """)

      assert nested_res["data"]["stepExecution"]["sessionLogs"] == nil
      assert [%{"code" => "history_read_limit_exceeded"}] = nested_res["errors"]

      summary_only_trace =
        graphql_result(ctx.conn, ctx.user, """
        { taskRunTrace(rootTaskRunId: "#{ctx.run.id}") { rootTaskRunId taskRuns { id } } }
        """)

      assert summary_only_trace["errors"] == nil
      assert summary_only_trace["data"]["taskRunTrace"]["rootTaskRunId"] == ctx.run.id

      {:ok, output_run} =
        Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :completed})

      {:ok, _big_output_exec} =
        Accounts.StepExecutions.insert(ctx.user.id, %{
          task_id: ctx.task.id,
          task_run_id: output_run.id,
          project_id: ctx.project.id,
          workflow_id: ctx.workflow.id,
          step_name: "big_output",
          status: "completed",
          output: String.duplicate("z", 10_000)
        })

      output_trace_res =
        graphql_result(ctx.conn, ctx.user, """
        { taskRunTrace(rootTaskRunId: "#{output_run.id}") { rootTaskRunId stepExecutions { id output } } }
        """)

      assert output_trace_res["data"]["taskRunTrace"] == nil
      assert [%{"code" => "history_read_limit_exceeded"}] = output_trace_res["errors"]
    end
  end
end
