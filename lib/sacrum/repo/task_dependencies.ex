defmodule Sacrum.Repo.TaskDependencies do
  @moduledoc """
  Functions for managing task dependencies with cycle detection.

  ## Error Contract

  - `add_dependency/2` returns `{:ok, dependency}` or `{:error, atom}`
  - `remove_dependency/2` returns `{:ok, dependency}` or `{:error, :not_found}`
  - `find_path/2` returns `{:ok, [task_ids]}` (empty list if no path exists)

  ## Domain-Specific Errors

  `add_dependency/2` may return `{:error, atom}` for:
  - `:different_projects` - when tasks belong to different projects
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

  @spec add_dependency(Task.t(), Task.t()) ::
          {:ok, TaskDependency.t()} | {:error, Ecto.Changeset.t()} | {:error, atom()}
  def add_dependency(%Task{} = task, %Task{} = depends_on) do
    cond do
      task.project_id != depends_on.project_id ->
        {:error, :different_projects}

      task.id == depends_on.id ->
        {:error, :self_dependency}

      would_create_cycle?(task.id, depends_on.id) ->
        {:error, :circular_dependency}

      true ->
        %TaskDependency{
          task_id: task.id,
          depends_on_id: depends_on.id,
          project_id: task.project_id,
          user_id: task.user_id
        }
        |> TaskDependency.changeset()
        |> Repo.insert()
    end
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
    # Build the recursive CTE query for transitive blockers
    base_query =
      from(d in TaskDependency,
        where: d.task_id == ^task.id,
        select: %{id: d.depends_on_id}
      )

    recursive_query =
      from(d in TaskDependency,
        join: b in fragment("blockers"),
        on: d.task_id == b.id,
        select: %{id: d.depends_on_id}
      )

    blocker_cte = union_all(base_query, ^recursive_query)

    # Main query using the CTE
    Task
    |> with_cte("blockers", as: ^blocker_cte)
    |> recursive_ctes(true)
    |> join(:inner, [t], b in fragment("blockers"), on: t.id == b.id)
    |> select([t], t)
    |> order_by([t], asc: t.inserted_at)
    |> distinct(true)
    |> Repo.all()
  end

  @doc "Workflow-assigned, unfinished dependents whose direct blockers have all completed."
  @spec list_unblocked_dependents(Task.t()) :: [Task.t()]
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
        where: is_nil(dependent.completed_at) and not is_nil(dependent.workflow_id),
        where: not exists(subquery(incomplete_blockers)),
        order_by: dependent.inserted_at,
        select: dependent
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

  defp would_create_cycle?(task_id, depends_on_id) do
    # Check if depends_on can reach task_id through existing dependencies
    # (i.e., task_id is already a transitive blocker of depends_on)
    reachable_from?(depends_on_id, task_id, MapSet.new())
  end

  defp reachable_from?(target, target, _visited), do: true

  defp reachable_from?(current, target, visited) do
    if MapSet.member?(visited, current) do
      false
    else
      visited = MapSet.put(visited, current)

      deps =
        Repo.all(from(d in TaskDependency, where: d.task_id == ^current, select: d.depends_on_id))

      Enum.any?(deps, fn dep_id -> reachable_from?(dep_id, target, visited) end)
    end
  end
end
