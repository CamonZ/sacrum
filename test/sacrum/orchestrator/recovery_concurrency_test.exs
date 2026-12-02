defmodule Sacrum.Orchestrator.RecoveryConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Sacrum.DataCase, only: [workflow_step_attrs: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.Orchestrator.{FSMData, TaskCompletion}
  alias Sacrum.Orchestrator.Routing.{HumanInput, WaitChildren}
  alias Sacrum.Orchestrator.ExecutionDispatcher
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Artifact, ArtifactLink, StepExecution, TaskRun}

  test "parent entry observes a child completion committed while acquiring its lock" do
    {data, child} = parent_and_child()

    supervisor = start_supervised!({Task.Supervisor, []})

    {_, result} =
      overlap(
        supervisor,
        child.__struct__,
        child.id,
        fn -> Repo.update!(TaskCompletion.completion_changeset(child)) end,
        fn -> WaitChildren.handle_wait_children_entry(data) end
      )

    assert {:advance_parent, _, []} = result

    committed(fn ->
      assert [%{output: output}] =
               Repo.all(from e in StepExecution, where: e.task_run_id == ^data.task_run_id)

      assert Jason.decode!(output)["counts"]["direct_done"] == 1
      refute Repo.exists?(from r in TaskRun, where: r.task_id == ^child.id)
    end)
  end

  test "a child completion holding its run lock can finish before parent entry retries" do
    {data, child} = parent_and_child()
    supervisor = start_supervised!({Task.Supervisor, []})

    child_run =
      committed(fn ->
        Fixtures.create_task_run(%{id: child.user_id}, child, %{
          parent_task_run_id: data.task_run_id,
          root_task_run_id: data.task_run_id
        })
      end)

    committed(fn ->
      assert {:ok, _} =
               Repo.transaction(fn ->
                 Repo.one!(from r in TaskRun, where: r.id == ^child_run.id, lock: "FOR UPDATE")

                 contender =
                   Task.Supervisor.async_nolink(supervisor, fn ->
                     committed(fn -> WaitChildren.handle_wait_children_entry(data) end)
                   end)

                 assert {:retry_entry, _, []} = Task.await(contender)

                 refute Repo.exists?(
                          from e in StepExecution, where: e.task_run_id == ^data.task_run_id
                        )

                 {:ok, :completed, _} =
                   TaskCompletion.handle_completion(%{
                     data
                     | task: child,
                       task_run_id: child_run.id,
                       task_run: child_run
                   })
               end)

      assert {:advance_parent, _, []} = WaitChildren.handle_wait_children_entry(data)

      assert Repo.aggregate(
               from(e in StepExecution, where: e.task_run_id == ^data.task_run_id),
               :count
             ) == 1
    end)
  end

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

  test "subscription observes a completion committed before dispatch returns" do
    {task, step, run} = committed(&create_workflow/0)
    supervisor = start_supervised!({Task.Supervisor, []})
    id = Ecto.UUID.generate()
    owner = self()
    handler = {__MODULE__, make_ref()}

    # Hold the dispatching process at COMMIT until a separate connection has
    # published completion, forcing it into the commit/subscription gap.
    complete =
      Task.Supervisor.async_nolink(supervisor, fn ->
        receive do
          :committed ->
            committed(fn ->
              attempt = Repo.get!(StepExecution, id)
              Accounts.StepExecutions.update(attempt, %{status: "completed", output: "fast"})
            end)
        end
      end)

    :ok =
      :telemetry.attach(
        handler,
        [:sacrum, :repo, :query],
        fn _, _, %{query: query}, _ ->
          if self() == owner and query == "commit" do
            :telemetry.detach(handler)
            send(complete.pid, :committed)
            send(owner, {:completion_at_commit, Task.await(complete)})
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, :dispatch, %{id: ^id, status: "started"}} =
             committed(fn ->
               ExecutionDispatcher.reserve(task, step, run, nil, execution_id: id)
             end)

    assert_received {:completion_at_commit, {:ok, %{id: ^id, status: "completed"}}}

    assert {:ok, %{id: ^id, status: "completed", output: "fast"}} =
             committed(fn -> Sacrum.Orchestrator.ExecutionEvents.subscribe_current(id) end)
  end

  test "a rejected execution failure rolls back the TaskRun failure and emits no notification" do
    {task, step, run} = committed(&create_workflow/0)

    {:ok, action, attempt} =
      committed(fn -> ExecutionDispatcher.reserve(task, step, run, nil, []) end)

    id = attempt.id
    :ok = Sacrum.Orchestrator.ExecutionEvents.subscribe(id)
    constraint = "reject_failed_attempt_#{System.unique_integer([:positive])}"

    committed(fn ->
      Repo.query!("ALTER TABLE step_executions ADD CONSTRAINT #{constraint}
        CHECK (id <> '#{id}' OR status <> 'failed') NOT VALID")

      try do
        assert_raise Ecto.ConstraintError, ~r/reject_failed_attempt/, fn ->
          ExecutionDispatcher.deliver(action, %{task | workspace: nil}, step, attempt, run)
        end

        assert %{status: :executing, ended_at: nil, latest_step_execution_id: ^id} =
                 Repo.reload!(run)

        assert %{status: "started", output: nil} = Repo.reload!(attempt)
        refute_received {:step_execution_status_changed, %{id: ^id}}
      after
        Repo.query!("ALTER TABLE step_executions DROP CONSTRAINT #{constraint}")
      end

      assert {:failed_run, :workspace_required} =
               ExecutionDispatcher.deliver(action, %{task | workspace: nil}, step, attempt, run)

      assert %{status: :failed, latest_step_execution_id: ^id} = Repo.reload!(run)
      assert %{status: "failed"} = Repo.reload!(attempt)
      assert_received {:step_execution_status_changed, %{id: ^id, status: "failed"}}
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

  for delivery <- [:draft, :artifact, :resume] do
    test "#{delivery} completion waiting behind stop rejects the response atomically" do
      {user, run, gate} = committed(&waiting_gate/0)
      supervisor = start_supervised!({Task.Supervisor, []})

      assert {{:ok, :stopped}, {:error, :human_input_execution_not_waiting}} =
               overlap(
                 supervisor,
                 TaskRun,
                 run.id,
                 fn -> Sacrum.Orchestrator.stop(run.task_id) end,
                 fn -> deliver(unquote(delivery), user, gate) end
               )

      committed(fn ->
        assert %{status: :stopped} = Repo.reload!(run)
        assert %{status: "cancelled", output: nil, draft: %{"ok" => true}} = Repo.reload!(gate)
        refute Repo.exists?(from a in Artifact, where: a.project_id == ^gate.project_id)
        refute Repo.exists?(from l in ArtifactLink, where: l.subject_id == ^gate.id)
      end)
    end
  end

  test "resume rechecks which attempt the run is waiting on after acquiring its lock" do
    {user, run, gate} = committed(&waiting_gate/0)
    supervisor = start_supervised!({Task.Supervisor, []})

    advance_cursor = fn ->
      {:ok, newer} =
        Accounts.StepExecutions.insert(user.id, %{
          project_id: gate.project_id,
          workflow_id: gate.workflow_id,
          step_id: gate.step_id,
          step_name: gate.step_name,
          task_id: gate.task_id,
          task_run_id: run.id,
          status: "waiting"
        })

      Repo.update!(TaskRun.update_changeset(run, %{latest_step_execution_id: newer.id}))
      newer.id
    end

    assert {latest, {:error, :human_input_execution_not_waiting}} =
             overlap(supervisor, TaskRun, run.id, advance_cursor, fn ->
               deliver(:resume, user, gate)
             end)

    committed(fn ->
      assert %{status: :waiting, latest_step_execution_id: ^latest} = Repo.reload!(run)
      assert %{status: "waiting", output: nil} = Repo.reload!(gate)
    end)
  end

  test "an entry with a stale seed cannot park the run after another gate visit" do
    {data, step, first} =
      committed(fn ->
        {user, run, first} = waiting_gate()

        {:ok, _} =
          complete_visit_response(user.id, first.id, true)

        first = Repo.preload(first, [:step, :task])

        data = %Sacrum.Orchestrator.FSMData{
          user_id: user.id,
          project_id: first.project_id,
          task: first.task,
          task_run_id: run.id,
          slot_id: 1
        }

        {data, first.step, first}
      end)

    supervisor = start_supervised!({Task.Supervisor, []})
    enter = fn -> HumanInput.handle_entry(data, data.task, step) end

    # A full visit returns the run to queued. Only the cursor reveals that
    # the contender rendered its config and seeded from the previous visit.
    complete_visit = fn ->
      {:parked, %{current_execution_id: id}, _} = enter.()

      {:ok, _} =
        complete_visit_response(data.user_id, id, false)

      id
    end

    assert {latest, {:stale_cursor, ^data, []}} =
             overlap(supervisor, TaskRun, data.task_run_id, complete_visit, enter)

    committed(fn ->
      assert %{status: :queued, latest_step_execution_id: ^latest} =
               Repo.get!(TaskRun, data.task_run_id)

      ids =
        Repo.all(from e in StepExecution, where: e.task_run_id == ^data.task_run_id, select: e.id)

      assert Enum.sort(ids) == Enum.sort([first.id, latest])
    end)
  end

  defp complete_visit_response(user_id, id, answer) do
    Ecto.Multi.new()
    |> HumanInput.append_completion_multi(user_id, id, {:response, %{"ok" => answer}})
    |> Repo.transaction()
  end

  defp deliver(:draft, user, gate), do: HumanInput.Draft.submit(user.id, gate.id)
  defp deliver(:resume, user, gate), do: HumanInput.resume(user.id, gate.id, %{"ok" => true})

  defp deliver(:artifact, user, gate) do
    Accounts.Artifacts.create_and_link(
      user.id,
      gate.project_id,
      %{filename: "answer.json", body: ~s({"ok":true})},
      %{subject_type: "step_execution", subject_id: gate.id, logical_name: "answer"}
    )
  end

  defp parent_and_child do
    committed(fn ->
      user = Fixtures.create_user()
      on_exit(fn -> committed(fn -> Repo.delete!(user) end) end)
      project = Fixtures.create_project(user)

      {workflow, [step]} =
        Fixtures.linear_workflow_fixture(user, project, [%{step_type: "wait_children"}])

      parent = Fixtures.create_task(user, project, workflow)
      run = Fixtures.create_task_run(user, parent)
      child = Fixtures.create_task(user, project, workflow)
      {:ok, child} = Accounts.Tasks.update(child, %{parent_id: parent.id})

      {%FSMData{
         user_id: user.id,
         project_id: project.id,
         task: parent,
         task_run_id: run.id,
         task_run: run,
         steps: %{step.id => step}
       }, child}
    end)
  end

  defp waiting_gate do
    user = Fixtures.create_user()
    on_exit(fn -> committed(fn -> Repo.delete!(user) end) end)
    project = Fixtures.create_project(user)
    workflow = Fixtures.create_workflow(user, project)

    step =
      Fixtures.create_step(user, workflow, %{
        step_type: "human_input",
        config: %{
          "artifact" => "answer",
          "output_schema" => %{
            "type" => "object",
            "properties" => %{"ok" => %{"type" => "boolean"}},
            "required" => ["ok"]
          }
        }
      })

    task = Fixtures.create_task(user, project, workflow)
    run = Fixtures.create_task_run(user, task)

    gate =
      Fixtures.create_step_execution(user, task, workflow, step, %{
        "task_run_id" => run.id,
        "status" => "waiting"
      })

    run =
      Repo.update!(
        TaskRun.update_changeset(run, %{status: :waiting, latest_step_execution_id: gate.id})
      )

    {:ok, %{complete: true}} = HumanInput.Draft.set(user.id, gate.id, %{"ok" => true})
    {user, run, gate}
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
    {Sacrum.Repo.Tasks.preload_for_rendering(task), Repo.preload(step, :workflow), run}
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
