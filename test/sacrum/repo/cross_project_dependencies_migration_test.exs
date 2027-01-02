defmodule Sacrum.Repo.CrossProjectDependenciesMigrationTest do
  @moduledoc "Runs the migration both ways inside the sandbox transaction, which restores the schema."
  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures, only: [create_user: 0, create_project: 1]

  alias Sacrum.Accounts
  alias Sacrum.Repo.Schemas.TaskDependency

  @version 20_270_102_060_000
  @module Sacrum.Repo.Migrations.AllowCrossProjectDependencies

  setup do
    user = create_user()
    project = create_project(user)
    [a, b, c] = for title <- ~w(a b c), do: task(user, project, title)
    {:ok, edge} = Accounts.Tasks.add_dependency(a, b)
    %{user: user, project: project, a: a, b: b, c: c, edge: edge}
  end

  test "existing and older-release edges keep their project as the blocker's", ctx do
    migrate(:down)
    migrate(:up)
    assert Repo.reload!(ctx.edge) == Repo.reload!(ctx.edge) |> Map.merge(identity(ctx.edge))

    # An older release does not know the column.
    now = DateTime.utc_now()

    Repo.insert_all("task_dependencies", [
      %{
        task_id: Ecto.UUID.dump!(ctx.b.id),
        depends_on_id: Ecto.UUID.dump!(ctx.c.id),
        project_id: Ecto.UUID.dump!(ctx.project.id),
        user_id: Ecto.UUID.dump!(ctx.user.id),
        inserted_at: now,
        updated_at: now
      }
    ])

    assert %{depends_on_project_id: project_id} = Repo.get_by!(TaskDependency, task_id: ctx.b.id)
    assert project_id == ctx.project.id
  end

  test "rollback refuses while an edge between projects exists", ctx do
    blocker = task(ctx.user, create_project(ctx.user), "other project")
    {:ok, edge} = Accounts.Tasks.add_dependency(ctx.a, blocker)

    assert_raise Postgrex.Error, ~r/cross-project dependencies exist/, fn -> migrate(:down) end

    assert Repo.reload!(edge).depends_on_project_id == blocker.project_id
  end

  defp identity(edge),
    do:
      Map.take(edge, [:id, :task_id, :depends_on_id, :project_id, :depends_on_project_id, :input])

  defp task(user, project, title) do
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: title})
    task
  end

  # The sandbox has one connection, which the migration lock would occupy.
  defp migrate(direction) do
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Code.require_file(
        Application.app_dir(
          :sacrum,
          "priv/repo/migrations/20270102060000_allow_cross_project_dependencies.exs"
        )
      )

      Ecto.Migrator.run(Repo, [{@version, @module}], direction,
        all: true,
        log: false,
        migration_lock: false
      )
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end
end
