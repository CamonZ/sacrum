defmodule Sacrum.Repo.Schemas.ProjectCheckout do
  @moduledoc "A project discovered at a location. It carries no execution policy or readiness."
  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key false
  schema "project_checkouts" do
    field :user_id, :binary_id
    field :project_id, :binary_id, primary_key: true
    field :location_id, :binary_id, primary_key: true
    field :reported_at, :utc_datetime_usec
  end
end
