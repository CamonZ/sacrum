defmodule Sacrum.Repo.TaskDependencies do
  @moduledoc """
  Functions for managing task dependencies with cycle detection.

  A task can depend on any task of the same user, also in another project.

  ## Error Contract

  - `add_dependency/2` returns `{:ok, dependency}` or `{:error, atom | changeset}`
  - `remove_dependency/2` returns `{:ok, dependency}` or `{:error, :not_found}`
  - `find_path/2` returns `{:ok, [task_ids]}` (empty list if no path exists)

  ## Domain-Specific Errors

  `add_dependency/2` may return `{:error, atom}` for:
  - `:not_found` - when tasks belong to different users
  - `:self_dependency` - when task depends on itself
  - `:circular_dependency` - when adding the dependency would create a cycle

  ## Preload Strategy

  Preloading is managed by callers. No automatic preloads are applied in this module.
  """

  import Ecto.Query
  alias Ecto.Adapters.SQL
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Repo.Schemas.TaskDependency
  alias Sacrum.Repo.Schemas.TaskRun

  @doc """
  Adds a dependency after checking for cycles under the user's dependency lock.

  Within a project it needs the blocker's source. Across projects it only orders
  the work until `Sacrum.Repo.DependencyInputs.put_input/4` declares more.
  """
  @spec add_dependency(Task.t(), Task.t()) ::
          {:ok, TaskDependency.t()} | {:error, Ecto.Changeset.t()} | {:error, atom()}
  def add_dependency(%Task{user_id: user_id}, %Task{user_id: other}) when user_id != other,
    do: {:error, :not_found}

  def add_dependency(%Task{id: id}, %Task{id: id}), do: {:error, :self_dependency}

  def add_dependency(%Task{} = task, %Task{} = depends_on) do
    Repo.transact(fn ->
      :ok = lock_dependencies(task.user_id)

      if blocked_by?(depends_on, task),
        do: {:error, :circular_dependency},
        else: insert_dependency(task, depends_on)
    end)
  end

  @doc """
  Serializes dependency additions of one user until the current transaction ends.

  Callers that also lock task rows take this lock first.
  """
  @spec lock_dependencies(Ecto.UUID.t()) :: :ok
  def lock_dependencies(user_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "task-dependencies:" <> Ecto.UUID.cast!(user_id)
    ])

    :ok
  end

  defp insert_dependency(task, depends_on) do
    %TaskDependency{
      task_id: task.id,
      depends_on_id: depends_on.id,
      project_id: task.project_id,
      depends_on_project_id: depends_on.project_id,
      user_id: task.user_id,
      input: if(task.project_id == depends_on.project_id, do: :source, else: :control)
    }
    |> TaskDependency.changeset()
    |> Repo.insert()
  end

  @spec remove_dependency(Task.t(), Task.t()) ::
          {:ok, TaskDependency.t()} | {:error, :not_found} | {:error, Ecto.Changeset.t()}
  def remove_dependency(%Task{} = task, %Task{} = depends_on) do
    case Repo.get_by(TaskDependency,
           task_id: task.id,
           depends_on_id: depends_on.id,
           project_id: task.project_id,
           user_id: task.user_id
         ) do
      nil -> {:error, :not_found}
      dep -> Repo.delete(dep)
    end
  end

  @spec get_direct_blockers(Task.t()) :: [Task.t()]
  def get_direct_blockers(%Task{id: task_id}) do
    Repo.all(
      from(d in TaskDependency,
        where: d.task_id == ^task_id,
        join: t in Task,
        on: t.id == d.depends_on_id,
        select: t,
        order_by: [asc: t.inserted_at]
      )
    )
  end

  @spec incomplete_direct_blocker_task_ids([String.t()]) :: [String.t()]
  def incomplete_direct_blocker_task_ids(task_ids) when is_list(task_ids),
    do: task_ids |> incomplete_direct_blockers() |> Map.keys()

  @doc "Maps each blocked task to its incomplete direct blockers, oldest first."
  @spec incomplete_direct_blockers([String.t()]) :: %{String.t() => [String.t()]}
  def incomplete_direct_blockers([]), do: %{}

  def incomplete_direct_blockers(task_ids) when is_list(task_ids) do
    task_ids = Enum.uniq(task_ids)

    blockers =
      Repo.all(
        from(d in TaskDependency,
          join: dep in Task,
          on: dep.id == d.depends_on_id,
          where: d.task_id in ^task_ids and is_nil(dep.completed_at),
          order_by: [dep.inserted_at, dep.id],
          select: {d.task_id, dep.id}
        )
      )

    Enum.group_by(blockers, &elem(&1, 0), &elem(&1, 1))
  end

  @spec get_blockers(Task.t()) :: [Task.t()]
  def get_blockers(%Task{} = task) do
    Repo.all(
      from t in Task,
        join: b in subquery(blocker_ids_query(task.id)),
        on: t.id == b.id,
        order_by: [asc: t.inserted_at]
    )
  end

  defp blocked_by?(task, blocker) do
    task.id
    |> blocker_ids_query()
    |> where([b], b.id == type(^blocker.id, :binary_id))
    |> Repo.exists?()
  end

  # UNION visits a blocker that several paths share once.
  defp blocker_ids_query(task_id) do
    direct =
      from d in TaskDependency, where: d.task_id == ^task_id, select: %{id: d.depends_on_id}

    transitive =
      from d in TaskDependency,
        join: b in fragment("blockers"),
        on: d.task_id == b.id,
        select: %{id: d.depends_on_id}

    "blockers"
    |> select([b], %{id: type(b.id, :binary_id)})
    |> with_cte("blockers", as: ^union(direct, ^transitive))
    |> recursive_ctes(true)
  end

  @doc """
  Workflow-assigned, unfinished dependents whose direct blockers have all completed.

  A dependent in another project is listed only with the queued run to wake. The run
  ID is nil for dependents in the task's own project, which can also start idle.
  """
  @spec list_unblocked_dependents(Task.t()) :: [{Task.t(), run_id :: String.t() | nil}]
  def list_unblocked_dependents(%Task{id: task_id}) do
    incomplete_blockers =
      from d in TaskDependency,
        join: blocker in Task,
        on: blocker.id == d.depends_on_id,
        where: d.task_id == parent_as(:dependent).id and is_nil(blocker.completed_at),
        select: 1

    Repo.all(
      from d in TaskDependency,
        where: d.depends_on_id == ^task_id,
        join: dependent in Task,
        as: :dependent,
        on: dependent.id == d.task_id,
        left_join: run in TaskRun,
        on:
          run.task_id == dependent.id and run.status == :queued and
            d.project_id != d.depends_on_project_id,
        where: is_nil(dependent.completed_at) and not is_nil(dependent.workflow_id),
        where: d.project_id == d.depends_on_project_id or not is_nil(run.id),
        where: not exists(subquery(incomplete_blockers)),
        order_by: dependent.inserted_at,
        select: {dependent, run.id}
    )
  end

  @spec get_blocking(Task.t()) :: [Task.t()]
  def get_blocking(%Task{id: task_id}) do
    Repo.all(
      from(d in TaskDependency,
        where: d.depends_on_id == ^task_id,
        join: t in Task,
        on: t.id == d.task_id,
        select: t,
        order_by: [asc: t.inserted_at]
      )
    )
  end

  @doc """
  Finds the shortest dependency path between two tasks using a recursive CTE.
  Returns {:ok, [task_ids]} or {:ok, []} if no path exists.
  """
  @spec find_path(Task.t(), Task.t()) :: {:ok, [String.t()]}
  def find_path(%Task{id: id}, %Task{id: id}), do: {:ok, [id]}

  def find_path(%Task{id: from_id}, %Task{id: to_id}) do
    {:ok, from_bin} = Ecto.UUID.dump(from_id)
    {:ok, to_bin} = Ecto.UUID.dump(to_id)

    sql = """
    WITH RECURSIVE path_search AS (
      SELECT depends_on_id AS current_id,
             ARRAY[$1::uuid, depends_on_id] AS path,
             1 AS depth
      FROM task_dependencies
      WHERE task_id = $1::uuid

      UNION ALL

      SELECT d.depends_on_id,
             ps.path || d.depends_on_id,
             ps.depth + 1
      FROM task_dependencies d
      JOIN path_search ps ON d.task_id = ps.current_id
      WHERE NOT (d.depends_on_id = ANY(ps.path))
    )
    SELECT path FROM path_search
    WHERE current_id = $2::uuid
    ORDER BY depth
    LIMIT 1
    """

    case SQL.query(Repo, sql, [from_bin, to_bin]) do
      {:ok, %{rows: [[path]]}} -> {:ok, Enum.map(path, &Ecto.UUID.cast!/1)}
      {:ok, %{rows: []}} -> {:ok, []}
    end
  end
end
