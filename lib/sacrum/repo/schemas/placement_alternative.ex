defmodule Sacrum.Repo.Schemas.PlacementAlternative do
  @moduledoc "One capability, with an optional version range, that can satisfy a requirement."
  use Ecto.Schema
  import Ecto.Changeset
  alias Sacrum.Capabilities

  @type t :: %__MODULE__{}
  @versioned [:tool, :service]
  @primary_key false
  embedded_schema do
    field :kind, Ecto.Enum, values: [:os, :tool, :service, :provider, :harness]
    field :name, :string
    field :minimum_version, :string
    field :below_version, :string
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(alternative, attrs) do
    alternative
    |> cast(attrs, [:kind, :name, :minimum_version, :below_version])
    |> validate_required([:kind, :name])
    |> normalize_name()
    |> validate_version(:minimum_version)
    |> validate_version(:below_version)
    |> validate_range()
  end

  # A rejected name may be a credential, so it is dropped from the changeset.
  defp normalize_name(changeset) do
    with {:ok, name} <- fetch_change(changeset, :name),
         {:ok, normalized} <- Capabilities.normalize_name(name) do
      put_change(changeset, :name, normalized)
    else
      _ ->
        changeset
        |> delete_change(:name)
        |> add_error(:name, "must be a capability name, not a path, command or credential")
    end
  end

  defp validate_version(changeset, field) do
    validate_change(changeset, field, fn _, version ->
      cond do
        not Capabilities.version?(version) ->
          [{field, "must be one to four dot-separated whole numbers"}]

        get_field(changeset, :kind) not in @versioned ->
          [{field, "applies only to tools and services"}]

        true ->
          []
      end
    end)
  end

  defp validate_range(%{valid?: true} = changeset) do
    minimum = get_field(changeset, :minimum_version)
    below = get_field(changeset, :below_version)

    if minimum && below && Capabilities.compare_versions(minimum, below) != :lt,
      do: add_error(changeset, :below_version, "must be higher than the minimum version"),
      else: changeset
  end

  defp validate_range(changeset), do: changeset
end
