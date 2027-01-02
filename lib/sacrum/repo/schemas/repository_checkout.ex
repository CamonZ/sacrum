defmodule Sacrum.Repo.Schemas.RepositoryCheckout do
  @moduledoc "The latest observation of one declared repository at one location."
  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key false
  schema "repository_checkouts" do
    field :user_id, :binary_id
    field :repository_id, :binary_id, primary_key: true
    field :location_id, :binary_id, primary_key: true
    field :ready, :boolean
    field :revision, :string
    field :reported_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
  end
end
