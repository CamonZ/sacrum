defmodule Sacrum.Orchestrator.TaskRunPlacementTest do
  use Sacrum.DataCase, async: true

  use ExUnitProperties

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.TaskRunPlacement
  alias Sacrum.QueryCounter
  alias Sacrum.Repo.Schemas.{StepExecution, Task}

  setup do
    user = Sacrum.OrchestratorFixtures.create_user()
    project = Sacrum.OrchestratorFixtures.create_project(user)
    {:ok, root_daemon, root_bootstrap} = Sacrum.Repo.Daemons.create(user.id)
    {:ok, other_daemon, other_bootstrap} = Sacrum.Repo.Daemons.create(user.id)

    {:ok, _root_daemon, _root_reconnect} =
      Accounts.Daemons.exchange_bootstrap(root_daemon.id, root_bootstrap)

    {:ok, _other_daemon, _other_reconnect} =
      Accounts.Daemons.exchange_bootstrap(other_daemon.id, other_bootstrap)

    {:ok, root_task} =
      Accounts.Tasks.insert(user.id, project.id, %{
        title: "Root",
        workspace: %{daemon_id: root_daemon.id, worktree_path: "/tmp/root"}
      })

    %{
      user: user,
      project: project,
      root_task: root_task,
      root_daemon: root_daemon,
      other_daemon: other_daemon
    }
  end

  test "assigns an unassigned child to the root daemon before admission", ctx do
    {:ok, child} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
        title: "Child",
        parent_id: ctx.root_task.id,
        workspace: %{worktree_path: "/tmp/child"}
      })

    {:ok, root_run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.root_task.id, %{
        status: :executing
      })

    {:ok, child_run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, child.id, %{
        status: :queued,
        parent_task_run_id: root_run.id,
        root_task_run_id: root_run.id
      })

    assert {:ok, %Task{} = placed_child, options} =
             TaskRunPlacement.resolve_admission_options(child, child_run)

    assert options[:daemon_id] == ctx.root_daemon.id
    assert placed_child.workspace.daemon_id == ctx.root_daemon.id
    assert placed_child.workspace.worktree_path == "/tmp/child"
    assert Repo.get!(Task, child.id).workspace.daemon_id == ctx.root_daemon.id
  end

  test "rejects a pre-existing child assignment to another daemon", ctx do
    {:ok, child} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
        title: "Conflicting Child",
        parent_id: ctx.root_task.id,
        workspace: %{daemon_id: ctx.other_daemon.id, worktree_path: "/tmp/other"}
      })

    root_run = root_affinity_run(ctx, %{status: :executing})

    {:ok, child_run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, child.id, %{
        status: :queued,
        parent_task_run_id: root_run.id,
        root_task_run_id: root_run.id
      })

    assert {:error, {:child_daemon_conflict, other_daemon, root_daemon}} =
             TaskRunPlacement.resolve_admission_options(child, child_run)

    assert other_daemon == ctx.other_daemon.id
    assert root_daemon == ctx.root_daemon.id
    assert Repo.get!(Task, child.id).workspace.daemon_id == ctx.other_daemon.id

    execution = %StepExecution{
      task_run_id: child_run.id,
      task_id: child.id,
      user_id: ctx.user.id,
      project_id: ctx.project.id
    }

    # Cancellation follows the owning tree even when a child's assignment conflicts.
    {{:ok, daemon_id}, [query]} =
      QueryCounter.capture(fn -> TaskRunPlacement.daemon_id_for_execution(execution) end)

    assert daemon_id == ctx.root_daemon.id
    assert query =~ "SELECT"

    assert {:error, :workspace_required} =
             TaskRunPlacement.daemon_id_for_execution(%{
               execution
               | user_id: Ecto.UUID.generate()
             })
  end

  property "root affinity admission and cancellation agree with walking parent links", ctx do
    check all(
            intermediate_owners <-
              list_of(member_of([:same, :other, :none]), min_length: 1, max_length: 4),
            leaf_owner <- member_of([:same, :other, :none]),
            limit <- member_of([nil, 1, 4]),
            max_runs: 20
          ) do
      root = root_affinity_run(ctx, %{status: :completed, max_concurrency: limit})

      owners = %{same: ctx.root_daemon.id, other: ctx.other_daemon.id, none: nil}
      tree = %{root.id => {root, ctx.root_task}}

      {tree, leaf, task} =
        Enum.reduce(intermediate_owners ++ [leaf_owner], {tree, root, ctx.root_task}, fn owner,
                                                                                         {tree,
                                                                                          parent,
                                                                                          _parent_task} ->
          {:ok, task} =
            Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{
              title: "Descendant",
              workspace: %{daemon_id: Map.fetch!(owners, owner), worktree_path: "/tmp/descendant"}
            })

          {:ok, run} =
            Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, task.id, %{
              parent_task_run_id: parent.id,
              root_task_run_id: root.id
            })

          {Map.put(tree, run.id, {run, task}), run, task}
        end)

      {ancestor, ancestor_task} = walk_to_root(tree, leaf.id)
      daemon_id = Task.workspace_daemon(ancestor_task)

      execution = %StepExecution{
        task_run_id: leaf.id,
        task_id: task.id,
        user_id: ctx.user.id,
        project_id: ctx.project.id
      }

      assert {:ok, ^daemon_id} = TaskRunPlacement.daemon_id_for_execution(execution)

      {result, statements} =
        QueryCounter.capture(fn -> TaskRunPlacement.resolve_admission_options(task, leaf) end)

      assert Enum.count(statements, &String.contains?(&1, ~s(FROM "daemons"))) == 1

      assert [root_lock, child_lock] =
               Enum.filter(statements, &String.contains?(&1, ~s(FROM "tasks")))

      assert root_lock =~ "FOR SHARE"
      assert child_lock =~ "FOR UPDATE"

      case Task.workspace_daemon(task) do
        child_daemon when child_daemon in [nil, daemon_id] ->
          assert {:ok, placed, options} = result
          assert Task.workspace_daemon(placed) == daemon_id
          assert options[:task_group_id] == ancestor.id
          assert options[:max_concurrency] == ancestor.max_concurrency
          assert options[:daemon_max_concurrency] == ctx.root_daemon.max_concurrency

        child_daemon ->
          assert result == {:error, {:child_daemon_conflict, child_daemon, daemon_id}}
      end
    end
  end

  defp root_affinity_run(ctx, attrs) do
    {:ok, run} = Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.root_task.id, attrs)
    Repo.update!(Ecto.Changeset.change(run, distributed_tickets: false))
  end

  defp walk_to_root(tree, id) do
    {run, task} = Map.fetch!(tree, id)
    if run.parent_task_run_id, do: walk_to_root(tree, run.parent_task_run_id), else: {run, task}
  end

  test "rejects a deleted task even if its stale workspace was valid", ctx do
    {:ok, run} = Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, ctx.root_task.id)
    Repo.delete!(ctx.root_task)

    assert {:error, :task_not_found} =
             TaskRunPlacement.resolve_admission_options(ctx.root_task, run)
  end

  test "refreshes first-time root assignment without using the stale task", ctx do
    :ok = connect_daemon(ctx.root_daemon.id, ctx.user.id)
    {:ok, stale_task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Unassigned"})
    {:ok, task_run} = Sacrum.Orchestrator.TaskRuns.Root.get_or_create(stale_task)
    assert Task.workspace_daemon(stale_task) == nil
    assert {:ok, task, options} = TaskRunPlacement.resolve_admission_options(stale_task, task_run)
    assert Task.workspace_daemon(task) == ctx.root_daemon.id
    assert options[:daemon_id] == ctx.root_daemon.id
  end

  test "returns a placement error when a root task has no daemon", ctx do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Unassigned"})

    {:ok, run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, task.id, %{status: :queued})

    assert {:error, :workspace_required} = TaskRunPlacement.resolve_admission_options(task, run)
  end
end
