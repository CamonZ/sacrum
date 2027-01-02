defmodule Sacrum.Orchestrator.CrossProjectDependenciesTest do
  @moduledoc "A ticket that depends on tasks of another project, through real orchestration."
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures, only: [executions_for_task: 1]
  import Sacrum.TicketFleet

  alias Phoenix.Socket.Message
  alias Sacrum.{Accounts, Peers}
  alias Sacrum.Orchestrator.TaskRegistry
  alias Sacrum.Repo.TaskRuns

  @revision String.duplicate("b", 40)

  # Blockers live in the fleet's project. The dependent has its own project,
  # workflow and machine.
  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)
    unset()
    backend = fleet()
    %{backend: backend, client: in_new_project(backend)}
  end

  describe "a queued dependent" do
    test "is woken once, by the last of its blockers, in its own project", ctx do
      %{backend: backend, client: client} = ctx
      [first, second] = blockers = for _ <- 1..2, do: blocker(backend)
      local = task(client, "ticket", nil, client.work, on(client.mac))
      {epic, dependent} = queued_dependent(client, blockers ++ [local])

      assert await_blocked(dependent) == [first.id, second.id, local.id]
      assert %{runnable: false, stoppable: true} = controls(client, dependent)

      finish(backend, second)
      finish(client, local)
      refute_command(dependent)
      assert await_blocked(dependent) == [first.id]

      # The completion itself wakes the dependent, without a recovery scan.
      finish(backend, first)
      mac = client.mac.id
      assert {^mac, execution} = receive_command(dependent)

      assert [%{id: ^execution} = started] = executions_for_task(dependent.id)
      assert started.project_id == client.project.id
      assert started.workflow_id == client.work.id
      assert run(dependent).root_task_run_id == run(epic).id

      recover()
      refute_command(dependent)
      complete(client, {mac, execution})
      await(fn -> run(epic).status == :completed end)
      assert [_] = executions_for_task(dependent.id)
    end

    test "is recovered once when the completion signal was lost in a restart", ctx do
      %{backend: backend, client: client} = ctx
      blocker = blocker(backend)
      {_, dependent} = queued_dependent(client, [blocker])
      assert await_blocked(dependent) == [blocker.id]

      stop_orchestrators(client.user)
      mark_completed(blocker)
      refute_command(dependent)

      recover()
      assert {_, execution} = receive_command(dependent)
      recover()
      refute_command(dependent)
      assert [%{id: ^execution}] = executions_for_task(dependent.id)
    end
  end

  test "an idle dependent is blocked and then ready, but never starts by itself", ctx do
    %{backend: backend, client: client} = ctx
    blocker = blocker(backend)
    dependent = task(client, "epic", nil, client.work, on(client.mac))
    depend(dependent, blocker)

    assert %{disabled_reason_code: "blocked"} = controls(client, dependent)
    assert ready(client) == []

    mutation = "mutation($id: Uuid4!) { runWorkflow(taskId: $id) { id } }"

    assert %{"errors" => [%{"message" => "Task has incomplete blockers"}]} =
             Peers.request(client.observer, mutation, %{id: dependent.id})

    finish(backend, blocker)
    recover()
    refute_command(dependent)
    assert run(dependent) == nil
    assert Registry.lookup(TaskRegistry, dependent.id) == []

    assert %{runnable: true} = controls(client, dependent)
    assert ready(client) == [dependent.id]
    start(client, dependent)
    assert {_, _} = receive_command(dependent)
  end

  describe "a blocker that is" do
    test "archived keeps blocking until it completes", ctx do
      %{backend: backend, client: client} = ctx
      blocker = blocker(backend)
      {_, dependent} = queued_dependent(client, [blocker])
      update!(backend, blocker, "archived: true")
      recover()
      assert await_blocked(dependent) == [blocker.id]

      mark_completed(blocker)
      recover()
      assert {_, _} = receive_command(dependent)
    end

    test "deleted stops blocking queued work and starts nothing idle", ctx do
      %{backend: backend, client: client} = ctx
      blocker = blocker(backend)
      {_, dependent} = queued_dependent(client, [blocker])
      idle = task(client, "ticket", nil, client.work, on(client.mac))
      depend(idle, blocker)
      assert await_blocked(dependent) == [blocker.id]

      mutation = "mutation($id: Uuid4!) { deleteTask(id: $id) { id } }"
      Peers.request!(backend.observer, mutation, %{id: blocker.id})

      recover()
      assert {_, _} = receive_command(dependent)
      assert run(idle) == nil
      assert idle.id in ready(client)
    end

    test "reopened blocks work that has not started and leaves started work alone", ctx do
      %{backend: backend, client: client} = ctx
      blocker = blocker(backend)
      finish(backend, blocker)

      started = task(client, "ticket", nil, client.work, on(client.mac))
      depend(started, blocker)
      start(client, started)
      assert {_, _} = command = receive_command(started)

      update!(backend, blocker, "completedAt: null")
      {_, waiting} = queued_dependent(client, [blocker])
      assert await_blocked(waiting) == [blocker.id]

      complete(client, command)
      await(fn -> run(started).status == :completed end)

      mark_completed(blocker)
      recover()
      assert {_, _} = receive_command(waiting)
      assert [_] = executions_for_task(started.id)
    end
  end

  test "deleting the dependent keeps its blocker", ctx do
    blocker = blocker(ctx.backend)
    dependent = task(ctx.client, "ticket", nil, ctx.client.work)
    depend(dependent, blocker)

    assert {:ok, _} = Accounts.Tasks.delete(dependent)
    assert Repo.reload!(blocker)
  end

  describe "a declared input" do
    test "looks for commits in the blocker's project", ctx do
      %{backend: backend, client: client} = ctx
      blocker = blocker(backend)
      {_, dependent} = queued_dependent(client, [blocker])
      declare(client, dependent, blocker, %{input: :source})
      {:ok, _} = Accounts.DependencyInputs.publish(client.user.id, blocker.id, [@revision])
      mark_completed(blocker)

      # The daemon learns where to look from the project that has the commit.
      assert Accounts.DependencyInputs.required_revisions(
               client.user.id,
               [backend.project.id, client.project.id]
             ) == %{backend.project.id => [@revision]}

      Peers.report_revisions(client.mac, client.project.id, [@revision])
      unmet = ["task:#{blocker.id} revision:#{@revision} (missing)"]
      await(fn -> match?(%{unmet: ^unmet}, run(dependent).admission_diagnosis) end)
      refute_command(dependent)

      Peers.report_revisions(client.mac, backend.project.id, [@revision])
      recover()
      assert {_, _} = receive_command(dependent)
    end

    test "finds an artifact of the blocker", ctx do
      %{backend: backend, client: client} = ctx
      blocker = blocker(backend)
      {_, dependent} = queued_dependent(client, [blocker])
      declare(client, dependent, blocker, %{input: :artifact, artifact_name: "schema"})
      mark_completed(blocker)
      await(fn -> match?(%{unmet: [_]}, run(dependent).admission_diagnosis) end)

      {:ok, _} =
        Accounts.Artifacts.create_and_link(
          backend.user.id,
          backend.project.id,
          %{filename: "schema.graphql", body: "type Query"},
          %{subject_type: "task", subject_id: blocker.id, logical_name: "schema"}
        )

      recover()
      assert {_, _} = receive_command(dependent)
    end
  end

  defp blocker(ctx), do: task(ctx, "epic", nil, ctx.work, on(ctx.omarchy))

  # The running epic gives its blocked ticket a queued run.
  defp queued_dependent(ctx, blockers) do
    epic = epic(ctx)
    dependent = task(ctx, "ticket", epic, ctx.work, %{pinned_location_id: ctx.mac.location_id})
    Enum.each(blockers, &depend(dependent, &1))
    start(ctx, epic)
    await(fn -> run(dependent) != nil end)
    {epic, dependent}
  end

  defp depend(task, blocker), do: {:ok, _} = Accounts.Tasks.add_dependency(task, blocker)

  defp declare(ctx, task, blocker, attrs) do
    {:ok, _} = Accounts.DependencyInputs.put_input(ctx.user.id, task.id, blocker.id, attrs)
  end

  defp finish(ctx, task) do
    start(ctx, task)
    complete(ctx, receive_command(task))
    await_signal(fn -> Repo.reload!(task).completed_at != nil end)
    await_signal(fn -> Registry.lookup(TaskRegistry, task.id) == [] end)
  end

  # Commits a completion whose signal never arrives.
  defp mark_completed(task),
    do: Repo.update!(change(Repo.reload!(task), completed_at: DateTime.utc_now()))

  defp update!(ctx, task, arguments) do
    mutation = "mutation($id: Uuid4!) { updateTask(id: $id, #{arguments}) { id } }"
    Peers.request!(ctx.observer, mutation, %{id: task.id})
  end

  defp controls(ctx, task) do
    {:ok, controls} = Sacrum.TaskRuns.RunControls.for_task(ctx.user.id, task.id)
    controls
  end

  defp ready(ctx) do
    query = "query($id: Uuid4!) { listReady(projectId: $id) { id } }"
    %{"listReady" => tasks} = Peers.request!(ctx.observer, query, %{id: ctx.project.id})
    Enum.map(tasks, & &1["id"])
  end

  defp await_blocked(task) do
    await(fn -> match?(%{admission_diagnosis: %{code: "blocked"}}, run(task)) end)
    recover()
    {:ok, run} = TaskRuns.fetch_active(conditions: [task_id: task.id])
    run.admission_diagnosis.blocker_task_ids
  end

  defp receive_command(%{id: id}) do
    assert_receive %Message{
                     topic: "daemon:" <> daemon,
                     event: "run_step",
                     payload: %{task_id: ^id, id: execution}
                   },
                   5_000

    {daemon, execution}
  end

  defp refute_command(%{id: id}),
    do: refute_receive(%Message{event: "run_step", payload: %{task_id: ^id}}, 100)

  # Unlike await/1 this must not stand in for the completion signal.
  defp await_signal(done?, attempts \\ 500) do
    unless done?.() do
      assert attempts > 0, "condition never held"
      Process.sleep(10)
      await_signal(done?, attempts - 1)
    end
  end
end
