defmodule Sacrum.Repo.ProjectRepositoriesConcurrencyTest do
  @moduledoc "Races writes that could leave a policy pointing at a deleted repository."
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts.{ProjectRepositories, Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Project, ProjectRepository, Task}
  alias Sacrum.Repo.Users

  setup do
    suffix = System.unique_integer([:positive])

    ctx =
      committed(fn ->
        {:ok, user} =
          Users.insert(%{
            email: "policy-race#{suffix}@example.com",
            username: "policy_race#{suffix}",
            password: "password123"
          })

        {:ok, project} = Projects.insert(user.id, %{name: "Fleet"})
        {:ok, task} = Tasks.insert(user.id, project.id, %{title: "Build"})
        attrs = %{name: "app", origin: "example.com/team/app"}
        {:ok, repository} = ProjectRepositories.create(user.id, project.id, attrs)
        %{user: user, project: project, task: task, repository: repository}
      end)

    on_exit(fn -> committed(fn -> Repo.delete!(ctx.user) end) end)
    ctx
  end

  for target <- [:project, :task] do
    test "deleting a repository never strands a #{target} policy", ctx do
      policy = %{version: 1, repository_ids: [ctx.repository.id]}

      require_repository = fn ->
        case unquote(target) do
          :project -> ProjectRepositories.set_policy(ctx.user.id, ctx.project.id, policy)
          :task -> ProjectRepositories.set_additions(ctx.user.id, ctx.task.id, policy)
        end
      end

      delete = fn -> ProjectRepositories.delete(ctx.user.id, ctx.repository.id) end
      results = race(ctx.project, [require_repository, delete])

      assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))

      {exists?, policies} =
        committed(fn ->
          {Repo.get(ProjectRepository, ctx.repository.id) != nil,
           [
             Repo.get!(Project, ctx.project.id).placement_policy,
             Repo.get!(Task, ctx.task.id).placement_additions
           ]}
        end)

      assert exists? == Enum.any?(policies, &(&1 != nil))
    end
  end

  # Holds the project row until PostgreSQL reports both contenders waiting on it.
  defp race(project, contenders) do
    parent = self()

    {:ok, tasks} =
      committed(fn ->
        Repo.transaction(fn ->
          Repo.one!(from p in Project, where: p.id == ^project.id, lock: "FOR UPDATE")
          tasks = Enum.map(contenders, &contend(&1, parent))

          backends =
            for %{pid: pid} <- tasks do
              assert_receive {:backend, ^pid, backend}, 5_000
              backend
            end

          await_blocked(backends, System.monotonic_time(:millisecond) + 5_000)
          tasks
        end)
      end)

    Elixir.Task.await_many(tasks, 10_000)
  end

  defp contend(fun, parent) do
    Elixir.Task.async(fn ->
      committed(fn ->
        %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
        send(parent, {:backend, self(), backend})
        fun.()
      end)
    end)
  end

  defp await_blocked(backends, deadline) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE pid = ANY($1) AND wait_event_type = 'Lock'",
        [backends]
      )

    if count != length(backends) do
      assert System.monotonic_time(:millisecond) < deadline, "writes did not contend"
      await_blocked(backends, deadline)
    end
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
