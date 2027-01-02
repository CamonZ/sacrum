defmodule Sacrum.Accounts.CheckoutInventories do
  @moduledoc "Strict checkout inventory protocol for authenticated daemons."
  alias Sacrum.Accounts.ProjectLocations
  alias Sacrum.Repo.CheckoutInventories
  alias Sacrum.Repo.Schemas.{CheckoutInventory, Daemon}
  alias Sacrum.RepositoryOrigin

  @max_checkouts 500
  @max_repositories 500
  @max_ttl_seconds 300
  @max_sequence 2_147_483_647
  @versions [1, 2]

  @type rejection ::
          :location_unbound
          | :invalid_report
          | :invalid_origin
          | :stale
          | {:unknown_projects, [binary()]}
          | {:unknown_repositories, [binary()]}

  @doc "Snapshot versions this server accepts."
  @spec versions() :: [pos_integer()]
  def versions, do: @versions

  @doc "Starts a generation for a new connection, making every earlier snapshot stale."
  @spec open(Daemon.t()) :: {:ok, CheckoutInventory.t()} | {:error, term()}
  def open(%Daemon{location_id: nil}), do: {:error, :location_unbound}
  def open(daemon), do: CheckoutInventories.open(daemon)

  @spec report(Daemon.t(), term()) ::
          {:ok, CheckoutInventories.accepted()} | {:error, rejection()}
  def report(%Daemon{location_id: nil}, _), do: {:error, :location_unbound}

  def report(
        daemon,
        %{
          "version" => version,
          "generation" => generation,
          "sequence" => sequence,
          "complete" => complete,
          "checkouts" => checkouts
        } = payload
      )
      when version in @versions and is_boolean(complete) and is_list(checkouts) and
             is_integer(sequence) and sequence in 1..@max_sequence do
    extension = Map.drop(payload, ~w(version generation sequence complete checkouts))

    with {:ok, generation} <- cast_uuid(generation),
         {:ok, repositories} <- parse_repositories(version, extension),
         {:ok, associations, origins} <- parse_checkouts(checkouts) do
      CheckoutInventories.record(daemon, generation, %{
        sequence: sequence,
        complete: complete,
        associations: associations,
        origins: origins,
        repositories: repositories
      })
    end
  end

  def report(_, _), do: {:error, :invalid_report}

  defp parse_repositories(1, extension) when extension == %{}, do: {:ok, nil}

  defp parse_repositories(2, %{"ttl_seconds" => ttl, "repositories" => entries} = extension)
       when map_size(extension) == 2 and is_integer(ttl) and ttl in 1..@max_ttl_seconds and
              is_list(entries) and length(entries) <= @max_repositories do
    parsed = Enum.map(entries, &parse_repository/1)

    with nil <- Enum.find(parsed, &match?({:error, _}, &1)),
         sorted = Enum.sort_by(parsed, & &1.id),
         ^sorted <- Enum.dedup_by(sorted, & &1.id) do
      {:ok, %{ttl_seconds: ttl, entries: sorted}}
    else
      {:error, _} = error -> error
      _duplicated -> {:error, :invalid_report}
    end
  end

  defp parse_repositories(_, _), do: {:error, :invalid_report}

  defp parse_repository(
         %{"repository_id" => id, "origin" => origin, "ready" => ready, "revision" => revision} =
           entry
       )
       when map_size(entry) == 4 and (is_boolean(ready) or is_nil(ready)) do
    with {:ok, id} <- cast_uuid(id),
         {:origin, {:ok, origin}} <- {:origin, RepositoryOrigin.canonicalize(origin)},
         true <- ProjectLocations.valid_revision?(ready, revision) do
      %{id: id, origin: origin, ready: ready, revision: revision}
    else
      {:origin, :error} -> {:error, :invalid_origin}
      _ -> {:error, :invalid_report}
    end
  end

  defp parse_repository(_), do: {:error, :invalid_report}

  defp parse_checkouts(checkouts) when length(checkouts) > @max_checkouts,
    do: {:error, :invalid_report}

  defp parse_checkouts(checkouts) do
    parsed = Enum.map(checkouts, &parse_checkout/1)

    case Enum.find(parsed, &match?({:error, _}, &1)) do
      nil -> {:ok, unique(parsed, :association), unique(parsed, :origin)}
      error -> error
    end
  end

  defp parse_checkout(%{"project_id" => id} = checkout) when map_size(checkout) == 1 do
    with {:ok, id} <- cast_uuid(id), do: {:association, id}
  end

  defp parse_checkout(%{"origin" => origin} = checkout) when map_size(checkout) == 1 do
    case RepositoryOrigin.canonicalize(origin) do
      {:ok, origin} -> {:origin, origin}
      :error -> {:error, :invalid_origin}
    end
  end

  defp parse_checkout(_), do: {:error, :invalid_report}

  defp cast_uuid(value) do
    with :error <- Ecto.UUID.cast(value), do: {:error, :invalid_report}
  end

  defp unique(parsed, kind),
    do: for({^kind, value} <- parsed, uniq: true, do: value) |> Enum.sort()
end
