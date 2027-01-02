defmodule Sacrum.Repo.TaskHierarchy do
  @moduledoc """
  Functions for managing task parent-child hierarchy.

  Parent assignments are checked under a project-scoped transaction lock.
  Database constraints enforce parent scope.

  ## Preload Strategy

  Preloading is managed by callers. No automatic preloads are applied in this module.
  Functions like `get_children/1` and `get_descendants/1` return
  task structs but do not automatically preload associations.
  """

  import Ecto.Changeset, only: [add_error: 3, get_field: 2]
  import Ecto.Query
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Task

  @doc "Serializes parent assignments until the current transaction ends."
  @spec lock_parent_assignments(Ecto.UUID.t()) :: :ok
  def lock_parent_assignments(project_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "task-parents:" <> Ecto.UUID.cast!(project_id)
    ])

    :ok
  end

  @doc "Checks an assignment while the caller holds the project hierarchy lock."
  @spec validate_parent(Ecto.Changeset.t(), Ecto.UUID.t() | nil) :: Ecto.Changeset.t()
  def validate_parent(%Ecto.Changeset{valid?: true} = changeset, parent_id)
      when is_binary(parent_id) do
    case Ecto.UUID.cast(parent_id) do
      {:ok, parent_id} ->
        task_id = get_field(changeset, :id)
        project_id = get_field(changeset, :project_id)

        if would_create_cycle?(task_id && Ecto.UUID.cast!(task_id), parent_id, project_id) do
          add_error(changeset, :parent_id, "would create a circular parent")
        else
          changeset
        end

      :error ->
        add_error(changeset, :parent_id, "is invalid")
    end
  end

  def validate_parent(changeset, _parent_id), do: changeset

  defp would_create_cycle?(nil, _parent_id, _project_id), do: false
  defp would_create_cycle?(id, id, _project_id), do: true

  defp would_create_cycle?(task_id, parent_id, project_id) do
    # Walk from the proposed parent toward the root, looking for the task.
    parent_id
    |> ancestor_ids_query(project_id)
    |> where([a], a.id == type(^task_id, :binary_id))
    |> Repo.exists?()
  end

  @doc "Selects the IDs of a task and its ancestors."
  @spec ancestor_ids_query(Ecto.UUID.t(), Ecto.UUID.t()) :: Ecto.Query.t()
  def ancestor_ids_query(task_id, project_id) do
    # UNION deduplicates visited rows, so even an existing cycle terminates.
    base =
      from(t in Task,
        where: t.id == ^task_id and t.project_id == ^project_id,
        select: %{id: t.id, parent_id: t.parent_id}
      )

    recurse =
      from(t in Task,
        join: a in fragment("task_ancestors"),
        on: t.id == a.parent_id,
        where: t.project_id == ^project_id,
        select: %{id: t.id, parent_id: t.parent_id}
      )

    ancestors = union(base, ^recurse)

    "task_ancestors"
    |> select([a], %{id: type(a.id, :binary_id)})
    |> with_cte("task_ancestors", as: ^ancestors)
    |> recursive_ctes(true)
  end

  @spec get_parent(Task.t()) :: {:ok, Task.t()} | {:error, :not_found}
  def get_parent(%Task{parent_id: nil}), do: {:error, :not_found}

  def get_parent(%Task{parent_id: parent_id}) do
    case Repo.get(Task, parent_id) do
      nil -> {:error, :not_found}
      parent -> {:ok, parent}
    end
  end

  @spec get_children(Task.t()) :: [Task.t()]
  def get_children(%Task{id: parent_id}) do
    Repo.all(
      from(t in Task,
        where: t.parent_id == ^parent_id,
        order_by: [asc: t.inserted_at]
      )
    )
  end

  @spec get_descendants(Task.t()) :: [Task.t()]
  def get_descendants(%Task{} = task) do
    Repo.all(descendants_query(from t in Task, where: t.parent_id == ^task.id))
  end

  @doc "Builds a recursive task query including the selected roots and their descendants."
  @spec descendants_query(Ecto.Query.t()) :: Ecto.Query.t()
  def descendants_query(roots) do
    descendant_cte =
      roots
      |> select([t], %{id: t.id})
      |> union_all(
        ^from(t in Task,
          join: d in fragment("descendants"),
          on: t.parent_id == d.id,
          select: %{id: t.id}
        )
      )

    Task
    |> with_cte("descendants", as: ^descendant_cte)
    |> recursive_ctes(true)
    |> join(:inner, [t], d in fragment("descendants"), on: t.id == d.id)
    |> select([t], t)
    |> order_by([t], asc: t.inserted_at, asc: t.id)
  end
end
