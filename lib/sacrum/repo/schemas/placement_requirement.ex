defmodule Sacrum.Repo.Schemas.PlacementRequirement do
  @moduledoc "A requirement met by any one of its alternatives, such as Docker or Podman."
  use Ecto.Schema
  import Ecto.Changeset
  alias Sacrum.Repo.Schemas.PlacementAlternative

  @type t :: %__MODULE__{}
  @max_alternatives 8
  @primary_key false
  embedded_schema do
    embeds_many :any_of, PlacementAlternative
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(requirement, attrs) do
    requirement
    |> cast(attrs, [])
    |> cast_embed(:any_of, required: true)
    |> validate_length(:any_of, max: @max_alternatives)
  end
end
