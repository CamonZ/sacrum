defmodule Sacrum.Repo.Schemas.CheckoutInventory do
  @moduledoc """
  Cursor of the latest accepted checkout inventory for an account's location.

  `completed_at` records the last complete snapshot and survives new
  generations. Until one is accepted, an unlisted project is unknown, not absent.
  For repositories that proof of absence lasts until `repositories_expire_at`.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key false
  schema "checkout_inventories" do
    field :user_id, :binary_id, primary_key: true
    field :location_id, :binary_id, primary_key: true
    field :generation, :binary_id
    field :sequence, :integer, default: 0
    field :digest, :binary
    field :completed_at, :utc_datetime_usec
    field :repositories_expire_at, :utc_datetime_usec
  end
end
