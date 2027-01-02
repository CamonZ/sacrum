defmodule Sacrum.Repo.Schemas.PlacementPolicy do
  @moduledoc """
  What work needs from a machine, as decided by the project's owner.

  A project stores its defaults and a ticket stores additions in the same shape.
  Observations live elsewhere and never change a policy.
  """
  use Ecto.Schema
  import Ecto.Changeset
  alias Sacrum.Capabilities
  alias Sacrum.Repo.Schemas.PlacementRequirement
  alias Sacrum.Tasks.Resources

  @type t :: %__MODULE__{}
  @version 1
  @max_repositories 100
  @max_requirements 32
  @max_resources 32
  @max_amount 9_007_199_254_740_991
  @primary_key false
  embedded_schema do
    field :version, :integer
    field :repository_ids, {:array, Ecto.UUID}, default: []
    field :resources, {:map, :integer}, default: %{}
    embeds_many :requirements, PlacementRequirement
  end

  @doc "Validates a complete policy. Resources are given as a list of names and amounts."
  @spec new(map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def new(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:version, :repository_ids])
    |> validate_required([:version])
    |> validate_inclusion(:version, [@version], message: "is not supported")
    |> update_change(:repository_ids, &Enum.uniq/1)
    |> validate_length(:repository_ids, max: @max_repositories)
    |> cast_embed(:requirements)
    |> validate_length(:requirements, max: @max_requirements)
    |> put_resources(Map.get(attrs, :resources, []))
    |> apply_action(:insert)
  end

  @doc """
  Combines project defaults with ticket additions. Every repository and
  requirement of both applies, with the larger amount of each resource, so
  additions cannot weaken the defaults.
  """
  @spec merge(t() | nil, t() | nil) :: t() | nil
  def merge(nil, additions), do: additions
  def merge(defaults, nil), do: defaults

  def merge(defaults, additions) do
    %{
      defaults
      | repository_ids: Enum.uniq(defaults.repository_ids ++ additions.repository_ids),
        requirements: Enum.uniq(defaults.requirements ++ additions.requirements),
        resources: Map.merge(defaults.resources, additions.resources, fn _, a, b -> max(a, b) end)
    }
  end

  # Names are normalized before they are checked, and only that form is stored.
  defp put_resources(changeset, resources) do
    with true <- is_list(resources) and length(resources) <= @max_resources,
         parsed = Enum.map(resources, &parse_resource/1),
         false <- :error in parsed,
         amounts = Map.new(parsed),
         true <- map_size(amounts) == length(parsed) do
      put_change(changeset, :resources, amounts)
    else
      _ ->
        add_error(
          changeset,
          :resources,
          "must name each of cpu_cores, memory_mib, disk_mib or accelerator:<name> at most once " <>
            "with a positive whole amount"
        )
    end
  end

  defp parse_resource(%{name: name, amount: amount}) when amount in 1..@max_amount do
    with {:ok, name} <- resource_name(String.split(name, ":", parts: 2)), do: {name, amount}
  end

  defp parse_resource(_), do: :error

  defp resource_name([quantity]) do
    with {:ok, name} <- Capabilities.normalize_name(quantity),
         true <- name in Resources.quantities() do
      {:ok, name}
    else
      _ -> :error
    end
  end

  defp resource_name([prefix, accelerator]) do
    with {:ok, "accelerator"} <- Capabilities.normalize_name(prefix),
         {:ok, name} <- Capabilities.normalize_name(accelerator) do
      {:ok, "accelerator:" <> name}
    else
      _ -> :error
    end
  end
end
