defmodule Sacrum.Repo.CheckoutInventories do
  @moduledoc """
  Serializes checkout inventories per account and location.

  Discovery never reads or writes `project_locations`, so a snapshot cannot
  change an owner's execution policy.
  """
  import Ecto.Query
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{CheckoutInventory, Daemon, Project, ProjectCheckout}

  @type snapshot :: %{
          sequence: pos_integer(),
          complete: boolean(),
          associations: [binary()],
          origins: [String.t()]
        }

  @spec open(Daemon.t()) :: {:ok, CheckoutInventory.t()} | {:error, Ecto.Changeset.t()}
  def open(daemon) do
    %CheckoutInventory{user_id: daemon.user_id, location_id: daemon.location_id}
    |> Ecto.Changeset.change(generation: Ecto.UUID.generate())
    |> Ecto.Changeset.foreign_key_constraint(:location_id)
    |> Repo.insert(
      on_conflict: {:replace, [:generation, :sequence, :digest]},
      conflict_target: [:user_id, :location_id]
    )
  end

  @spec record(Daemon.t(), binary(), snapshot()) ::
          {:ok, %{sequence: pos_integer(), project_ids: [binary()]}}
          | {:error, :stale | {:unknown_projects, [binary()]}}
  def record(daemon, generation, snapshot) do
    digest = digest(snapshot)

    Repo.transact(fn ->
      with %CheckoutInventory{} = inventory <- locked(daemon, generation),
           :ok <- advance(inventory, snapshot, digest) do
        {:ok, %{sequence: snapshot.sequence, project_ids: discovered(inventory)}}
      else
        nil -> {:error, :stale}
        error -> error
      end
    end)
  end

  defp digest(snapshot) do
    :crypto.hash(
      :sha256,
      Jason.encode!([snapshot.complete, snapshot.associations, snapshot.origins])
    )
  end

  defp locked(daemon, generation) do
    Repo.one(
      from i in CheckoutInventory,
        where:
          i.user_id == ^daemon.user_id and i.location_id == ^daemon.location_id and
            i.generation == ^generation,
        lock: "FOR UPDATE"
    )
  end

  defp advance(%{sequence: sequence, digest: digest}, %{sequence: sequence}, digest), do: :ok

  defp advance(%{sequence: current}, %{sequence: sequence}, _) when sequence <= current,
    do: {:error, :stale}

  defp advance(inventory, snapshot, digest) do
    with {:ok, project_ids} <- resolve(inventory.user_id, snapshot) do
      now = DateTime.utc_now()

      upsert(inventory, project_ids, now)
      if snapshot.complete, do: remove_unlisted(inventory, project_ids)

      Repo.update!(
        Ecto.Changeset.change(inventory,
          sequence: snapshot.sequence,
          digest: digest,
          completed_at: if(snapshot.complete, do: now, else: inventory.completed_at)
        )
      )

      :ok
    end
  end

  # The key-share lock keeps matched projects alive until their rows commit.
  defp resolve(user_id, %{associations: associations, origins: origins}) do
    project_ids =
      Repo.all(
        from p in Project,
          where: p.user_id == ^user_id,
          where: p.id in ^associations or p.origin in ^origins,
          order_by: p.id,
          select: p.id,
          lock: "FOR KEY SHARE"
      )

    case associations -- project_ids do
      [] -> {:ok, project_ids}
      unknown -> {:error, {:unknown_projects, unknown}}
    end
  end

  defp upsert(inventory, project_ids, now) do
    rows =
      for id <- project_ids do
        %{
          user_id: inventory.user_id,
          location_id: inventory.location_id,
          project_id: id,
          reported_at: now
        }
      end

    Repo.insert_all(ProjectCheckout, rows,
      on_conflict: {:replace, [:reported_at]},
      conflict_target: [:project_id, :location_id]
    )
  end

  defp remove_unlisted(inventory, project_ids) do
    Repo.delete_all(from c in checkouts(inventory), where: c.project_id not in ^project_ids)
  end

  defp discovered(inventory) do
    Repo.all(from c in checkouts(inventory), order_by: c.project_id, select: c.project_id)
  end

  defp checkouts(%{user_id: user_id, location_id: location_id}) do
    from c in ProjectCheckout, where: c.user_id == ^user_id and c.location_id == ^location_id
  end
end
