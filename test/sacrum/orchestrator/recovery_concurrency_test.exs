defmodule Sacrum.Orchestrator.RecoveryConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Sacrum.DataCase, only: [workflow_step_attrs: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{ExecutionDispatcher, PromptRenderer}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}

  test "overlapping reconcilers share an attempt and only one terminal report wins" do
    {task, step, run} = committed(&create_workflow/0)
    supervisor = start_supervised!({Task.Supervisor, []})

    dispatch = fn ->
      ExecutionDispatcher.create_and_dispatch(task, step, run, nil, reuse_active: true)
    end

    {{:ok, attempt}, {:ok, concurrent}} = overlap(supervisor, TaskRun, run.id, dispatch, dispatch)
    assert concurrent.id == attempt.id

    complete = fn output ->
      Accounts.StepExecutions.update(attempt, %{status: "completed", output: output})
    end

    {{:ok, winner}, {:error, %Ecto.Changeset{}}} =
      overlap(supervisor, StepExecution, attempt.id, fn -> complete.("A") end, fn ->
        complete.("B")
      end)

    committed(fn ->
      assert {:ok, ^winner} = complete.("A")

      assert [%{id: id, output: "A"}] =
               Repo.all(from e in StepExecution, where: e.task_run_id == ^run.id)

      assert id == attempt.id
    end)
  end

  test "stop preserves a completion committed while cancellation waits on the attempt" do
    {task, step, run} = committed(&create_workflow/0)
    supervisor = start_supervised!({Task.Supervisor, []})

    {:ok, attempt} =
      committed(fn -> ExecutionDispatcher.create_and_dispatch(task, step, run, nil) end)

    id = attempt.id
    :ok = Sacrum.Orchestrator.ExecutionEvents.subscribe(id)
    :ok = SacrumWeb.Endpoint.subscribe("daemon:#{task.workspace.daemon_id}")

    {{:ok, _}, {:ok, :stopped}} =
      overlap(
        supervisor,
        StepExecution,
        attempt.id,
        fn -> Accounts.StepExecutions.update(attempt, %{status: "completed", output: "done"}) end,
        fn -> Sacrum.Orchestrator.stop(task.id) end
      )

    assert_received {:step_execution_status_changed, %{id: ^id, status: "completed"}}
    refute_received {:step_execution_status_changed, %{id: ^id, status: "cancelled"}}

    refute_received %Phoenix.Socket.Broadcast{
      event: "cancel_step",
      payload: %{step_execution_id: ^id}
    }

    committed(fn ->
      assert %{status: "completed", output: "done"} = Repo.reload!(attempt)
      assert %{status: :stopped} = Repo.reload!(run)
    end)
  end

  test "completion cannot replace a cancellation after stop commits" do
    {task, step, run} = committed(&create_workflow/0)

    committed(fn ->
      {:ok, attempt} = ExecutionDispatcher.create_and_dispatch(task, step, run, nil)
      assert {:ok, :stopped} = Sacrum.Orchestrator.stop(task.id)

      assert {:error, rejected} =
               Accounts.StepExecutions.update(attempt, %{status: "completed", output: "late"})

      assert Keyword.has_key?(rejected.errors, :status)
      assert %{status: "cancelled"} = Repo.reload!(attempt)
      assert %{status: :stopped} = Repo.reload!(run)
    end)
  end

  test "stop rechecks the run after a competing failure commits" do
    {task, _step, run} = committed(&create_workflow/0)
    supervisor = start_supervised!({Task.Supervisor, []})

    {{:ok, failed}, {:ok, :not_running}} =
      overlap(
        supervisor,
        TaskRun,
        run.id,
        fn -> Sacrum.Orchestrator.TaskRuns.Failure.mark_if_active(run, :dispatch_failed) end,
        fn -> Sacrum.Orchestrator.stop(task.id) end
      )

    committed(fn ->
      assert %{status: :failed, outcome_kind: "dispatch_failed", stop_requested_at: nil} =
               Repo.reload!(run)

      assert Repo.reload!(run).ended_at == failed.ended_at
    end)
  end

  defp create_workflow do
    {:ok, user} =
      Repo.Users.insert(%{
        email: "recovery-race@example.com",
        username: "recovery_race",
        password: "password123"
      })

    on_exit(fn -> committed(fn -> Repo.delete!(user) end) end)
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Recovery race"})
    {:ok, workflow} = Accounts.Workflows.insert(user.id, project.id, %{name: "Recovery"})

    {:ok, step} =
      Accounts.WorkflowSteps.insert(
        user.id,
        workflow_step_attrs(%{
          workflow_id: workflow.id,
          project_id: project.id,
          name: "A",
          config: %{prompt: "A"}
        })
      )

    {:ok, daemon, bootstrap} = Accounts.Daemons.create(user.id)
    {:ok, _, _} = Accounts.Daemons.exchange_bootstrap(daemon.id, bootstrap)

    {:ok, task} =
      Accounts.Tasks.insert(user.id, project.id, %{
        title: "Recovery",
        workspace: %{daemon_id: daemon.id, worktree_path: "/tmp/recovery"}
      })

    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    {:ok, run} = Accounts.TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})
    {PromptRenderer.preload_for_rendering(task), Repo.preload(step, :workflow), run}
  end

  # Hold the row until PostgreSQL confirms the second connection is blocked.
  defp overlap(supervisor, schema, id, first, second) do
    owner = self()

    {:ok, {winner, contender}} =
      committed(fn ->
        Repo.transaction(fn ->
          Repo.one!(from row in schema, where: row.id == ^id, lock: "FOR UPDATE")

          contender =
            Task.Supervisor.async_nolink(supervisor, fn ->
              committed(fn ->
                %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
                send(owner, {:contender, pid})
                second.()
              end)
            end)

          assert_receive {:contender, pid}, 5_000
          await_lock(pid, System.monotonic_time(:millisecond) + 5_000)
          {first.(), contender}
        end)
      end)

    {winner, Task.await(contender)}
  end

  defp await_lock(pid, deadline) do
    %{rows: [[blocked?]]} =
      Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid])

    unless blocked? do
      assert System.monotonic_time(:millisecond) < deadline
      await_lock(pid, deadline)
    end
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
