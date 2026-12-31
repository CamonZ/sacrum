defmodule Sacrum.Accounts.CheckoutInventories do
  @moduledoc "Strict checkout inventory protocol for authenticated daemons."
  alias Sacrum.Repo.CheckoutInventories
  alias Sacrum.Repo.Schemas.{CheckoutInventory, Daemon}
  alias Sacrum.RepositoryOrigin

  @max_checkouts 500
  @max_sequence 2_147_483_647

  @type rejection ::
          :location_unbound
          | :invalid_report
          | :invalid_origin
          | :stale
          | {:unknown_projects, [binary()]}

  @doc "Starts a generation for a new connection, making every earlier snapshot stale."
  @spec open(Daemon.t()) :: {:ok, CheckoutInventory.t()} | {:error, term()}
  def open(%Daemon{location_id: nil}), do: {:error, :location_unbound}
  def open(daemon), do: CheckoutInventories.open(daemon)

  @spec report(Daemon.t(), term()) ::
          {:ok, %{sequence: pos_integer(), project_ids: [binary()]}} | {:error, rejection()}
  def report(%Daemon{location_id: nil}, _), do: {:error, :location_unbound}

  def report(
        daemon,
        %{
          "version" => 1,
          "generation" => generation,
          "sequence" => sequence,
          "complete" => complete,
          "checkouts" => checkouts
        } = payload
      )
      when map_size(payload) == 5 and is_boolean(complete) and is_list(checkouts) and
             is_integer(sequence) and sequence in 1..@max_sequence do
    with {:ok, generation} <- cast_uuid(generation),
         {:ok, associations, origins} <- parse_checkouts(checkouts) do
      CheckoutInventories.record(daemon, generation, %{
        sequence: sequence,
        complete: complete,
        associations: associations,
        origins: origins
      })
    end
  end

  def report(_, _), do: {:error, :invalid_report}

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
