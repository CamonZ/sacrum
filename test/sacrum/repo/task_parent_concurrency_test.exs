defmodule Sacrum.Repo.TaskParentConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts.{Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Task, as: TaskSchema
  alias Sacrum.Repo.Schemas.User
  alias Sacrum.Repo.Tasks, as: TasksRepo
  alias Sacrum.Repo.Users

  test "an overlapping reverse assignment sees the first committed parent" do
    {user, project, first, second} =
      committed(fn ->
        {:ok, user} =
          Users.insert(%{
            email: "parent-race@example.com",
            username: "parent_race",
            password: "password123"
          })

        {:ok, project} = Projects.insert(user.id, %{name: "Parent race"})
        {:ok, first} = Tasks.insert(project, %{title: "First"})
        {:ok, second} = Tasks.insert(project, %{title: "Second"})
        {user, project, first, second}
      end)

    on_exit(fn ->
      committed(fn -> Repo.delete_all(from u in User, where: u.id == ^user.id) end)
    end)

    supervisor = start_supervised!({Task.Supervisor, []})
    test_process = self()

    contender =
      committed(fn ->
        {:ok, contender} =
          Repo.transaction(fn ->
            assert {:ok, _} = Tasks.update(first, %{parent_id: second.id})

            contender =
              Task.Supervisor.async_nolink(supervisor, fn ->
                committed(fn ->
                  send(test_process, {:contender_backend, backend_pid()})
                  TasksRepo.update(TaskSchema.update_changeset(second, %{parent_id: first.id}))
                end)
              end)

            assert_receive {:contender_backend, backend}, 5_000
            await_blocked(backend, backend_pid(), System.monotonic_time(:millisecond) + 5_000)
            contender
          end)

        contender
      end)

    assert {:error, changeset} = Task.await(contender, 10_000)
    assert {"would create a circular parent", []} = changeset.errors[:parent_id]

    committed(fn ->
      assert Repo.all(
               from t in TaskSchema,
                 where: t.project_id == ^project.id,
                 select: {t.id, t.parent_id}
             )
             |> Map.new() == %{first.id => second.id, second.id => nil}
    end)
  end

  defp await_blocked(contender, writer, deadline) do
    %{rows: [[blockers]]} = Repo.query!("SELECT pg_blocking_pids($1)", [contender])

    unless writer in blockers do
      assert System.monotonic_time(:millisecond) < deadline,
             "the reverse parent assignment did not block on the first writer"

      await_blocked(contender, writer, deadline)
    end
  end

  defp backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
