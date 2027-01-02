defmodule Sacrum.Accounts.Projects do
  @moduledoc """
  User-scoped project operations with business logic.

  All operations are scoped to a specific user via `get_by/2` and `list_by/1-2`.
  """

  use Sacrum.GenericResource,
    repo: Sacrum.Repo.Projects,
    preloads: [],
    default_order: [asc: :inserted_at]

  alias Sacrum.Repo
  alias Sacrum.Repo.Projects, as: ProjectsRepo
  alias Sacrum.Repo.Schemas.Project

  @doc "Returns the IDs that are not projects of the user."
  @spec unknown_ids(String.t(), [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def unknown_ids(_, []), do: []
  def unknown_ids(user_id, ids), do: ids -- ProjectsRepo.owned_ids(user_id, ids)

  @doc """
  Insert a new project for a user.

  Automatically creates a default "Backlog" workflow with an initial step.
  """
  @spec insert(String.t(), map()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def insert(user_id, attrs) when is_binary(user_id) do
    ProjectsRepo.insert(user_id, attrs)
  end

  @doc """
  Update a project.

  Setting the key prefix for the first time numbers the project's existing
  tasks in the database, so the returned project is reloaded to carry the
  advanced task counter.
  """
  @spec update(Project.t(), map()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def update(%Project{} = project, attrs) do
    changeset = Project.update_changeset(project, attrs)

    case ProjectsRepo.update(changeset) do
      {:ok, updated} ->
        if Map.has_key?(changeset.changes, :key_prefix),
          do: {:ok, Repo.reload!(updated)},
          else: {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Delete a project.
  """
  @spec delete(Project.t()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def delete(%Project{} = project) do
    ProjectsRepo.delete(project)
  end
end
