defmodule Sacrum.Repo.Schemas.ProjectRepository do
  @moduledoc """
  A repository the owner declared as part of a project.

  The ID is stable across renames and origin changes. Local paths are never
  stored.
  """
  use Ecto.Schema
  import Ecto.Changeset
  alias Sacrum.RepositoryOrigin
  alias Sacrum.TaskRuns.Redaction

  @type t :: %__MODULE__{}
  @name_format ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "project_repositories" do
    field :user_id, :binary_id
    field :project_id, :binary_id
    field :name, :string
    field :origin, :string
    timestamps(type: :utc_datetime_usec)
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(repository, attrs) do
    repository
    |> cast(attrs, [:name, :origin])
    |> validate_required([:name, :origin])
    |> validate_format(:name, @name_format,
      message: "must be letters, digits, dots, dashes or underscores, without a path"
    )
    |> validate_change(:name, &reject_credential/2)
    |> RepositoryOrigin.canonicalize_change(:origin)
    |> unique_constraint(:name, name: :project_repositories_project_id_name_index)
    |> unique_constraint(:origin, name: :project_repositories_project_id_origin_index)
  end

  defp reject_credential(field, name) do
    case Redaction.redact(name) do
      {_, true} -> [{field, "must not contain a credential"}]
      _ -> []
    end
  end
end
