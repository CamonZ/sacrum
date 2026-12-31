defmodule Sacrum.Repo.Schemas.ArtifactRevision do
  @moduledoc """
  A superseded version of an artifact, archived when a later write replaces it.

  Rows are never updated. The current version lives on the artifact itself.
  `producing_execution_id` is nil when no execution is known to have written
  the content. It has no foreign key, so it outlives a deleted execution.
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key false
  @foreign_key_type :binary_id

  schema "artifact_revisions" do
    belongs_to :artifact, Sacrum.Repo.Schemas.Artifact, primary_key: true
    field :revision, :integer, primary_key: true
    field :filename, :string
    field :body, :string
    field :producing_execution_id, :binary_id
    field :written_at, :utc_datetime_usec
  end
end
