defmodule Sacrum.Accounts.TaskRunLogHistoryTest do
  use Sacrum.DataCase, async: false
  use ExUnitProperties

  import Ecto.Query

  alias Sacrum.Accounts.{Projects, SessionLogs, StepExecutions, TaskRuns, Tasks, Workflows}
  alias Sacrum.QueryCounter
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{SessionLog, StepExecution, TaskRun}
  alias Sacrum.Repo.Users

  setup do
    user = create_user()
    {:ok, project} = Projects.insert(user.id, %{name: "Log History Project"})
    {:ok, workflow} = Workflows.insert(user.id, project.id, %{name: "Delivery"})
    {:ok, task} = Tasks.insert(user.id, project.id, %{title: "History Task"})

    %{user: user, project: project, workflow: workflow, task: task}
  end

  defp create_user do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Users.insert(%{
        email: "log-history-#{suffix}@example.com",
        username: "loghistory#{suffix}",
        password: "password123"
      })

    user
  end

  defp at(seconds), do: DateTime.add(~U[2026-12-01 12:00:00.000000Z], seconds, :second)

  defp create_execution(ctx, run, step_name, inserted_at, extra \\ %{}) do
    attrs =
      Map.merge(
        %{
          task_id: ctx.task.id,
          task_run_id: run.id,
          project_id: ctx.project.id,
          workflow_id: ctx.workflow.id,
          step_name: step_name,
          status: "completed"
        },
        extra
      )

    {:ok, exec} = StepExecutions.insert(ctx.user.id, attrs)

    Repo.update_all(
      from(e in StepExecution, where: e.id == ^exec.id),
      set: [inserted_at: inserted_at, updated_at: inserted_at]
    )

    Repo.get!(StepExecution, exec.id)
  end

  defp insert_logs(ctx, exec, specs) do
    rows =
      Enum.with_index(specs, 1)
      |> Enum.map(fn {{ts, payload_size}, index} ->
        event_id = "ev-#{exec.id}-#{System.unique_integer([:positive])}-#{index}"

        content =
          Jason.encode!(%{
            "schema_version" => 1,
            "event_id" => event_id,
            "stream_id" => "s1",
            "sequence" => index,
            "type" => "text",
            "semantics" => "final",
            "payload" => %{"text" => String.duplicate("a", payload_size)}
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
      end)

    if rows != [], do: Repo.insert_all(SessionLog, rows)
    rows
  end

  defp drain_run_pages(user_id, run_id, opts, cursor \\ nil, acc \\ []) do
    page_opts = if cursor, do: Keyword.put(opts, :cursor, cursor), else: opts
    {:ok, page} = TaskRuns.list_log_history_for_run(user_id, run_id, page_opts)

    next_acc = acc ++ page.entries

    if page.has_more do
      assert is_binary(page.next_cursor)
      drain_run_pages(user_id, run_id, opts, page.next_cursor, next_acc)
    else
      assert page.next_cursor == nil
      next_acc
    end
  end

  defp drain_execution_index(user_id, run_id, limit, cursor \\ nil, acc \\ []) do
    opts = if cursor, do: [limit: limit, cursor: cursor], else: [limit: limit]
    {:ok, page} = TaskRuns.list_execution_index_for_run(user_id, run_id, opts)

    next_acc = acc ++ page.entries

    if page.has_more do
      assert is_binary(page.next_cursor)
      drain_execution_index(user_id, run_id, limit, page.next_cursor, next_acc)
    else
      assert page.next_cursor == nil
      next_acc
    end
  end

  defp drain_execution_logs(user_id, run_id, exec_id, opts, cursor \\ nil, acc \\ []) do
    page_opts = if cursor, do: Keyword.put(opts, :cursor, cursor), else: opts

    {:ok, page} =
      TaskRuns.list_log_history_for_execution(user_id, run_id, exec_id, page_opts)

    next_acc = acc ++ page.entries

    if page.has_more do
      assert is_binary(page.next_cursor)
      drain_execution_logs(user_id, run_id, exec_id, opts, page.next_cursor, next_acc)
    else
      assert page.next_cursor == nil
      next_acc
    end
  end

  defp execution_spec_gen do
    log_spec =
      StreamData.tuple({
        StreamData.integer(0..3),
        StreamData.integer(1..60)
      })

    StreamData.fixed_map(%{
      exec_second: StreamData.integer(0..3),
      logs: StreamData.list_of(log_spec, max_length: 4)
    })
  end

  property "execution-first and run-wide cursor pagination match in-memory newest-first oracle across ties, empty executions, and oversized entries",
           ctx do
    check all(
            exec_specs <- StreamData.list_of(execution_spec_gen(), max_length: 5),
            limit <- StreamData.integer(1..4),
            max_bytes <- StreamData.integer(220..500),
            max_entry_bytes <- StreamData.integer(130..max_bytes),
            max_runs: 25
          ) do
      {:ok, run} =
        TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :completed})

      built =
        exec_specs
        |> Enum.with_index(1)
        |> Enum.map(fn {%{exec_second: exec_sec, logs: log_specs}, idx} ->
          exec = create_execution(ctx, run, "step_#{idx}", at(exec_sec))
          rows = insert_logs(ctx, exec, Enum.map(log_specs, fn {sec, sz} -> {at(sec), sz} end))
          {exec, rows}
        end)

      expected_execs =
        built
        |> Enum.sort_by(fn {exec, _rows} -> {exec.inserted_at, exec.id} end, :desc)
        |> Enum.map(fn {exec, rows} -> {exec.id, rows != []} end)

      actual_execs =
        ctx.user.id
        |> drain_execution_index(run.id, limit)
        |> Enum.map(&{&1.id, &1.has_logs})

      assert actual_execs == expected_execs

      expected_logs =
        built
        |> Enum.flat_map(fn {exec, rows} -> Enum.map(rows, &{exec, &1}) end)
        |> Enum.sort_by(
          fn {exec, row} -> {exec.inserted_at, exec.id, row.inserted_at, row.id} end,
          :desc
        )
        |> Enum.map(fn {exec, row} ->
          bytes = byte_size(row.content)
          {exec.id, row.id, bytes > max_entry_bytes, bytes}
        end)

      page_opts = [limit: limit, max_bytes: max_bytes, max_entry_bytes: max_entry_bytes]

      actual_run_logs =
        ctx.user.id
        |> drain_run_pages(run.id, page_opts)
        |> Enum.map(fn entry ->
          log = entry.session_log

          if log.oversized do
            assert log.content == nil
          else
            assert byte_size(log.content) == log.content_bytes
          end

          {entry.step_execution.id, log.id, log.oversized, log.content_bytes}
        end)

      assert actual_run_logs == expected_logs

      actual_exec_first_logs =
        ctx.user.id
        |> drain_execution_index(run.id, limit)
        |> Enum.flat_map(fn exec ->
          ctx.user.id
          |> drain_execution_logs(run.id, exec.id, page_opts)
          |> Enum.map(&{exec.id, &1.id, &1.oversized, &1.content_bytes})
        end)

      assert actual_exec_first_logs == expected_logs
    end
  end

  test "resolves explicit run, active run, latest started run, or nil for a task without full history",
       ctx do
    assert {:ok, nil} = TaskRuns.resolve_for_task(ctx.user.id, ctx.task.id)

    {:ok, older_done} =
      TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :completed})

    {:ok, newer_done} =
      TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :failed})

    Repo.update_all(from(r in TaskRun, where: r.id == ^older_done.id),
      set: [started_at: at(1), inserted_at: at(1), updated_at: at(100)]
    )

    Repo.update_all(from(r in TaskRun, where: r.id == ^newer_done.id),
      set: [started_at: at(5), inserted_at: at(5), updated_at: at(5)]
    )

    assert {:ok, resolved} = TaskRuns.resolve_for_task(ctx.user.id, ctx.task.id)
    assert resolved.id == newer_done.id

    assert {:ok, explicit} = TaskRuns.resolve_for_task(ctx.user.id, ctx.task.id, older_done.id)
    assert explicit.id == older_done.id

    {:ok, active} =
      TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :executing})

    Repo.update_all(from(r in TaskRun, where: r.id == ^active.id),
      set: [started_at: at(2), updated_at: at(2)]
    )

    assert {:ok, resolved_active} = TaskRuns.resolve_for_task(ctx.user.id, ctx.task.id)
    assert resolved_active.id == active.id

    {:ok, other_task} = Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Other Task"})
    assert {:error, :not_found} = TaskRuns.resolve_for_task(ctx.user.id, other_task.id, active.id)
  end

  test "exposes logless retry, finish, wait, and failed executions first and traverses back into logged attempts",
       ctx do
    {:ok, run} = TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :executing})

    logged_attempt = create_execution(ctx, run, "implement", at(1), %{status: "failed"})
    [l1, l2] = insert_logs(ctx, logged_attempt, [{at(10), 20}, {at(11), 20}])

    wait_step =
      create_execution(ctx, run, "wait_children", at(2), %{
        step_type: :wait_children,
        status: "completed"
      })

    finish_step =
      create_execution(ctx, run, "finish", at(3), %{
        step_type: :finish,
        status: "completed"
      })

    logless_retry = create_execution(ctx, run, "implement", at(4), %{status: "in_progress"})

    {:ok, index_page} = TaskRuns.list_execution_index_for_run(ctx.user.id, run.id, limit: 10)

    assert Enum.map(index_page.entries, &{&1.id, &1.has_logs}) == [
             {logless_retry.id, false},
             {finish_step.id, false},
             {wait_step.id, false},
             {logged_attempt.id, true}
           ]

    {:ok, retry_logs} =
      TaskRuns.list_log_history_for_execution(ctx.user.id, run.id, logless_retry.id)

    assert retry_logs.step_execution.id == logless_retry.id
    assert retry_logs.step_execution.has_logs == false
    assert retry_logs.entries == []
    assert retry_logs.has_more == false

    [first_live] = insert_logs(ctx, logless_retry, [{at(20), 20}])

    {:ok, retry_logs_after} =
      TaskRuns.list_log_history_for_execution(ctx.user.id, run.id, logless_retry.id)

    assert retry_logs_after.step_execution.has_logs == true
    assert Enum.map(retry_logs_after.entries, & &1.id) == [first_live.id]

    {:ok, prev_logs} =
      TaskRuns.list_log_history_for_execution(ctx.user.id, run.id, logged_attempt.id)

    assert Enum.map(prev_logs.entries, & &1.id) == [l2.id, l1.id]

    assert {:ok, summary} =
             TaskRuns.get_execution_summary_for_run(ctx.user.id, run.id, finish_step.id)

    assert summary.step_type == :finish
    assert summary.has_logs == false
  end

  test "returns explicit oversized marker without loading body and preserves reachability of older logs",
       ctx do
    {:ok, run} = TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id)
    exec = create_execution(ctx, run, "huge_step", at(1))

    [older, huge] = insert_logs(ctx, exec, [{at(1), 20}, {at(2), 5_000}])

    {:ok, page1} =
      TaskRuns.list_log_history_for_execution(ctx.user.id, run.id, exec.id,
        limit: 1,
        max_bytes: 1_000,
        max_entry_bytes: 500
      )

    assert [marker] = page1.entries
    assert marker.id == huge.id
    assert marker.oversized == true
    assert marker.content == nil
    assert marker.content_bytes == byte_size(huge.content)
    assert page1.has_more == true
    assert is_binary(page1.next_cursor)

    {:ok, page2} =
      TaskRuns.list_log_history_for_execution(ctx.user.id, run.id, exec.id,
        limit: 1,
        max_bytes: 1_000,
        max_entry_bytes: 500,
        cursor: page1.next_cursor
      )

    assert [normal] = page2.entries
    assert normal.id == older.id
    assert normal.oversized == false
    assert normal.content == older.content
    assert page2.has_more == false
    assert page2.next_cursor == nil
  end

  test "rejects legacy trace when execution output exceeds byte limit even with zero logs", ctx do
    {:ok, run} = TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id)

    _exec =
      create_execution(ctx, run, "large_output_step", at(1), %{
        output: String.duplicate("z", 10_000)
      })

    assert {:error, :history_read_limit_exceeded} =
             TaskRuns.get_trace(ctx.user.id, run.id,
               include_step_executions: true,
               include_session_logs: false,
               legacy_limits: [max_executions: 50, max_logs: 50, max_bytes: 2_000]
             )
  end

  test "concurrent newer writes do not cause missing or duplicate entries while paging backward",
       ctx do
    {:ok, run} = TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :executing})
    exec1 = create_execution(ctx, run, "step_1", at(1))
    exec2 = create_execution(ctx, run, "step_2", at(2))

    [l1, l2] = insert_logs(ctx, exec1, [{at(10), 10}, {at(11), 10}])
    [l3, l4] = insert_logs(ctx, exec2, [{at(20), 10}, {at(21), 10}])

    {:ok, page1} = TaskRuns.list_log_history_for_run(ctx.user.id, run.id, limit: 2)
    assert Enum.map(page1.entries, & &1.session_log.id) == [l4.id, l3.id]
    assert page1.has_more == true

    _newer_in_exec2 = insert_logs(ctx, exec2, [{at(30), 10}])
    exec3 = create_execution(ctx, run, "step_3", at(3))
    _newer_in_exec3 = insert_logs(ctx, exec3, [{at(40), 10}])

    {:ok, page2} =
      TaskRuns.list_log_history_for_run(ctx.user.id, run.id,
        limit: 2,
        cursor: page1.next_cursor
      )

    assert Enum.map(page2.entries, & &1.session_log.id) == [l2.id, l1.id]
    assert page2.has_more == false
  end

  test "enforces cross-owner and cross-run denial across all history reads", ctx do
    {:ok, run} = TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id)
    {:ok, other_run} = TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id)
    exec = create_execution(ctx, run, "owned_step", at(1))
    _logs = insert_logs(ctx, exec, [{at(1), 10}])

    stranger = create_user()

    assert {:error, :not_found} = TaskRuns.resolve_for_task(stranger.id, ctx.task.id)
    assert {:error, :not_found} = TaskRuns.list_execution_index_for_run(stranger.id, run.id)

    assert {:error, :not_found} =
             TaskRuns.get_execution_summary_for_run(stranger.id, run.id, exec.id)

    assert {:error, :not_found} =
             TaskRuns.list_log_history_for_execution(stranger.id, run.id, exec.id)

    assert {:error, :not_found} = TaskRuns.list_log_history_for_run(stranger.id, run.id)
    assert {:error, :not_found} = TaskRuns.get_trace(stranger.id, run.id)
    assert {:error, :not_found} = SessionLogs.list_for_step_execution(stranger.id, exec.id)

    assert {:error, :not_found} =
             TaskRuns.get_execution_summary_for_run(ctx.user.id, other_run.id, exec.id)

    assert {:error, :not_found} =
             TaskRuns.list_log_history_for_execution(ctx.user.id, other_run.id, exec.id)
  end

  test "keeps query count, rows read, response bytes, and memory bounded across run growth and concurrent opens",
       ctx do
    build_run = fn exec_count, logs_per_exec ->
      {:ok, run} =
        TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.task.id, %{status: :completed})

      for i <- 1..exec_count do
        exec = create_execution(ctx, run, "step_#{i}", at(i * 10))
        specs = for j <- 1..logs_per_exec, do: {at(i * 10 + j), 1_000}
        insert_logs(ctx, exec, specs)
      end

      run
    end

    small_run = build_run.(2, 60)
    large_run = build_run.(12, 100)

    open_run = fn run ->
      {{:ok, idx_page}, idx_stmts} =
        QueryCounter.capture(fn ->
          TaskRuns.list_execution_index_for_run(ctx.user.id, run.id, limit: 20)
        end)

      latest_exec = hd(idx_page.entries)

      {{:ok, log_page}, log_stmts} =
        QueryCounter.capture(fn ->
          TaskRuns.list_log_history_for_execution(ctx.user.id, run.id, latest_exec.id, limit: 25)
        end)

      payload_bytes =
        log_page.entries
        |> Enum.map(&byte_size(&1.content))
        |> Enum.sum()

      %{
        index_queries: length(idx_stmts),
        log_queries: length(log_stmts),
        entry_count: length(log_page.entries),
        payload_bytes: payload_bytes
      }
    end

    small_metrics = open_run.(small_run)
    large_metrics = open_run.(large_run)

    assert small_metrics.index_queries == 2
    assert large_metrics.index_queries == 2
    assert small_metrics.log_queries == 4
    assert large_metrics.log_queries == 4
    assert small_metrics.entry_count == 25
    assert large_metrics.entry_count == 25
    assert abs(large_metrics.payload_bytes - small_metrics.payload_bytes) < 512

    {{:error, :history_read_limit_exceeded}, trace_statements} =
      QueryCounter.capture(fn ->
        TaskRuns.get_trace(ctx.user.id, large_run.id)
      end)

    assert length(trace_statements) == 3

    parent = self()

    concurrent_results =
      1..6
      |> Task.async_stream(
        fn _ ->
          Ecto.Adapters.SQL.Sandbox.allow(Repo, parent, self())
          {:ok, idx} = TaskRuns.list_execution_index_for_run(ctx.user.id, large_run.id, limit: 20)
          latest = hd(idx.entries)
          TaskRuns.list_log_history_for_execution(ctx.user.id, large_run.id, latest.id, limit: 25)
        end,
        max_concurrency: 6,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, res} -> res end)

    assert Enum.all?(concurrent_results, fn
             {:ok, %{entries: entries, has_more: true}} -> length(entries) == 25
             _ -> false
           end)
  end
end
