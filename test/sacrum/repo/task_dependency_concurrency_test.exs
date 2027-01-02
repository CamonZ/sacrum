defmodule Sacrum.Repo.TaskDependencyConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts.{Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{TaskDependency, User}
  alias Sacrum.Repo.Users

  setup do
    {user, tasks} =
      committed(fn ->
        {:ok, user} =
          Users.insert(%{
            email: "dependency-race@example.com",
            username: "dependency_race",
            password: "password123"
          })

        tasks =
          for name <- ["First", "Second", "Third"] do
            {:ok, project} = Projects.insert(user.id, %{name: name})
            {:ok, task} = Tasks.insert(project, %{title: name})
            task
          end

        {user, tasks}
      end)

    on_exit(fn ->
      committed(fn -> Repo.delete_all(from u in User, where: u.id == ^user.id) end)
    end)

    %{tasks: tasks, supervisor: start_supervised!({Task.Supervisor, []})}
  end

  # Each entry point closes the cycle First -> Second -> Third -> First while the
  # edge First -> Second is still uncommitted.
  for {name, circular} <- [
        add_dependency: :circular_dependency,
        sync_dependencies: "would create a circular dependency",
        update: "would create a circular dependency"
      ] do
    test "#{name} sees an edge that another project is committing", ctx do
      [first, second, third] = ctx.tasks
      {:ok, _} = committed(fn -> Tasks.add_dependency(second, third) end)
      test_process = self()

      contender =
        committed(fn ->
          {:ok, contender} =
            Repo.transaction(fn ->
              {:ok, _} = Tasks.update(first, %{depends_on_ids: [second.id]})

              contender =
                Task.Supervisor.async_nolink(ctx.supervisor, fn ->
                  committed(fn ->
                    send(test_process, {:contender_backend, backend_pid()})
                    block(unquote(name), third, first)
                  end)
                end)

              assert_receive {:contender_backend, backend}, 5_000
              await_blocked(backend, backend_pid(), System.monotonic_time(:millisecond) + 5_000)
              contender
            end)

          contender
        end)

      assert Task.await(contender, 10_000) == {:error, unquote(circular)}

      edges =
        committed(fn ->
          Repo.all(
            from d in TaskDependency,
              where: d.user_id == ^first.user_id,
              select: {d.task_id, d.depends_on_id}
          )
        end)

      assert Enum.sort(edges) == Enum.sort([{first.id, second.id}, {second.id, third.id}])
    end
  end

  defp block(:add_dependency, task, blocker), do: Tasks.add_dependency(task, blocker)
  defp block(:sync_dependencies, task, blocker), do: Tasks.sync_dependencies(task, [blocker.id])
  defp block(:update, task, blocker), do: Tasks.update(task, %{depends_on_ids: [blocker.id]})

  defp await_blocked(contender, writer, deadline) do
    %{rows: [[blockers]]} = Repo.query!("SELECT pg_blocking_pids($1)", [contender])

    unless writer in blockers do
      assert System.monotonic_time(:millisecond) < deadline,
             "the closing dependency did not wait for the first writer"

      await_blocked(contender, writer, deadline)
    end
  end

  defp backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
