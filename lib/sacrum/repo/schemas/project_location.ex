defmodule Sacrum.Repo.Schemas.ProjectLocation do
  @moduledoc "Desired membership and the latest observation for its current generation."
  use Ecto.Schema
  @type t :: %__MODULE__{}
  @primary_key false
  schema "project_locations" do
    field :user_id, :binary_id
    field :project_id, :binary_id, primary_key: true
    field :location_id, :binary_id, primary_key: true
    field :enabled, :boolean
    field :generation, :binary_id
    field :ready, :boolean
    field :revision, :string
    field :sequence, :integer
    field :reported_at, :utc_datetime_usec
  end
end
