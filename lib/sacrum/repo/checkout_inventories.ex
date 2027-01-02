defmodule Sacrum.Repo.CheckoutInventories do
  @moduledoc """
  Serializes checkout inventories per account and location.

  Discovery never reads or writes `project_locations`, so a snapshot cannot
  change an owner's execution policy.
  """
  import Ecto.Query
  alias Sacrum.Repo

  alias Sacrum.Repo.Schemas.{
    CheckoutInventory,
    Daemon,
    Project,
    ProjectCheckout,
    ProjectRepository,
    RepositoryCheckout
  }

  @typedoc "Declared repositories in a version 2 snapshot. Nil when the snapshot has none to cover."
  @type repositories :: %{
          ttl_seconds: pos_integer(),
          entries: [
            %{
              id: binary(),
              origin: String.t(),
              ready: boolean() | nil,
              revision: String.t() | nil
            }
          ]
        }

  @type snapshot :: %{
          sequence: pos_integer(),
          complete: boolean(),
          associations: [binary()],
          origins: [String.t()],
          repositories: repositories() | nil
        }

  @type accepted :: %{
          required(:sequence) => pos_integer(),
          required(:project_ids) => [binary()],
          optional(:repository_ids) => [binary()]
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
          {:ok, accepted()}
          | {:error,
             :stale | {:unknown_projects, [binary()]} | {:unknown_repositories, [binary()]}}
  def record(daemon, generation, snapshot) do
    digest = digest(snapshot)

    Repo.transact(fn ->
      with %CheckoutInventory{} = inventory <- locked(daemon, generation),
           :ok <- advance(inventory, snapshot, digest) do
        {:ok, accepted(inventory, snapshot)}
      else
        nil -> {:error, :stale}
        error -> error
      end
    end)
  end

  defp digest(snapshot) do
    :crypto.hash(
      :sha256,
      Jason.encode!([
        snapshot.complete,
        snapshot.associations,
        snapshot.origins,
        snapshot.repositories
      ])
    )
  end

  defp accepted(inventory, %{repositories: nil} = snapshot),
    do: %{sequence: snapshot.sequence, project_ids: discovered(inventory)}

  defp accepted(inventory, snapshot) do
    ids =
      from c in repository_checkouts(inventory),
        order_by: c.repository_id,
        select: c.repository_id

    inventory
    |> accepted(%{snapshot | repositories: nil})
    |> Map.put(:repository_ids, Repo.all(ids))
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
    with {:ok, project_ids} <- resolve(inventory.user_id, snapshot),
         :ok <- verify_repositories(inventory.user_id, snapshot.repositories) do
      now = DateTime.utc_now()

      upsert(inventory, project_ids, now)
      if snapshot.complete, do: remove_unlisted(inventory, project_ids)

      Repo.update!(
        Ecto.Changeset.change(inventory,
          sequence: snapshot.sequence,
          digest: digest,
          completed_at: if(snapshot.complete, do: now, else: inventory.completed_at),
          repositories_expire_at: record_repositories(inventory, snapshot, now)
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

  defp verify_repositories(_, nil), do: :ok

  # The share lock holds each declared origin until the observation commits.
  defp verify_repositories(user_id, %{entries: entries}) do
    declared =
      Repo.all(
        from r in ProjectRepository,
          where: r.user_id == ^user_id and r.id in ^Enum.map(entries, & &1.id),
          order_by: r.id,
          select: {r.id, r.origin},
          lock: "FOR SHARE"
      )

    case for(entry <- entries, {entry.id, entry.origin} not in declared, do: entry.id) do
      [] -> :ok
      unknown -> {:error, {:unknown_repositories, unknown}}
    end
  end

  # Returns how long the location's list of repositories proves absence.
  defp record_repositories(inventory, %{repositories: nil}, _),
    do: inventory.repositories_expire_at

  defp record_repositories(inventory, %{repositories: repositories} = snapshot, now) do
    expires_at = DateTime.add(now, repositories.ttl_seconds)

    rows =
      for entry <- repositories.entries do
        %{
          user_id: inventory.user_id,
          location_id: inventory.location_id,
          repository_id: entry.id,
          ready: entry.ready,
          revision: entry.revision,
          reported_at: now,
          expires_at: expires_at
        }
      end

    Repo.insert_all(RepositoryCheckout, rows,
      on_conflict: {:replace, [:ready, :revision, :reported_at, :expires_at]},
      conflict_target: [:repository_id, :location_id]
    )

    if snapshot.complete do
      listed = Enum.map(rows, & &1.repository_id)

      Repo.delete_all(
        from c in repository_checkouts(inventory), where: c.repository_id not in ^listed
      )

      expires_at
    else
      inventory.repositories_expire_at
    end
  end

  defp repository_checkouts(%{user_id: user_id, location_id: location_id}) do
    from c in RepositoryCheckout, where: c.user_id == ^user_id and c.location_id == ^location_id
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
