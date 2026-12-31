defmodule Sacrum.Repo.ProjectLocations do
  @moduledoc "Serializes owner changes and daemon observations for project locations."
  import Ecto.Query
  alias Sacrum.Repo

  alias Sacrum.Repo.Schemas.{
    ApiToken,
    CheckoutInventory,
    Daemon,
    Project,
    ProjectCheckout,
    ProjectLocation,
    Task,
    TaskWorkspace
  }

  @fresh_seconds 300

  @typedoc "Independent discovery, policy and readiness facts for one project and location."
  @type availability :: %{
          location_id: binary(),
          discovery: :unknown | :present | :absent,
          policy: :undecided | :allowed | :denied,
          readiness: :unknown | :stale | :not_ready | :ready,
          available: boolean(),
          discovered_at: DateTime.t() | nil
        }

  # Only a complete inventory proves absence. Without one, clients that never
  # send inventories keep their membership-based eligibility.
  defmacrop checkout_ready(membership, checkout, inventory, cutoff) do
    quote do
      unquote(membership).enabled and unquote(membership).ready and
        unquote(membership).reported_at > unquote(cutoff) and
        (not is_nil(unquote(checkout).project_id) or is_nil(unquote(inventory).completed_at))
    end
  end

  @spec list(binary(), binary()) :: [ProjectLocation.t()]
  def list(user_id, project_id) do
    user_id
    |> owned()
    |> where(project_id: ^project_id)
    |> Repo.all()
  end

  @doc "Memberships of one account in listing order, for single and batched reads."
  @spec owned(binary()) :: Ecto.Query.t()
  def owned(user_id) do
    from m in ProjectLocation, where: m.user_id == ^user_id, order_by: m.location_id
  end

  @doc "Availability by project for every location that is discovered there or has a policy."
  @spec availability(binary(), [binary()]) :: %{binary() => [availability()]}
  def availability(user_id, project_ids) do
    cutoff = freshness_cutoff()

    Daemon
    |> join(:inner, [d], p in Project, on: p.user_id == d.user_id)
    |> where([d, p], d.user_id == ^user_id and p.id in ^project_ids)
    |> order_by([d], d.location_id)
    |> join_checkouts()
    |> where([_, _, m, c], not is_nil(m.project_id) or not is_nil(c.project_id))
    |> select([d, p, m, c, i], %{
      project_id: p.id,
      location_id: d.location_id,
      enabled: m.enabled,
      ready: m.ready,
      fresh: m.reported_at > ^cutoff,
      discovered_at: c.reported_at,
      completed_at: i.completed_at,
      available: coalesce(checkout_ready(m, c, i, ^cutoff), false)
    })
    |> Repo.all()
    |> Enum.group_by(& &1.project_id, &describe/1)
  end

  defp describe(row) do
    row
    |> Map.take([:location_id, :available, :discovered_at])
    |> Map.merge(%{
      discovery: discovery(row),
      policy: policy(row.enabled),
      readiness: readiness(row)
    })
  end

  defp discovery(%{discovered_at: %DateTime{}}), do: :present
  defp discovery(%{completed_at: %DateTime{}}), do: :absent
  defp discovery(_), do: :unknown

  defp policy(nil), do: :undecided
  defp policy(true), do: :allowed
  defp policy(false), do: :denied

  defp readiness(%{ready: nil}), do: :unknown
  defp readiness(%{fresh: false}), do: :stale
  defp readiness(%{ready: true}), do: :ready
  defp readiness(%{ready: false}), do: :not_ready

  @spec desired(Daemon.t()) :: [map()]
  def desired(%Daemon{location_id: nil}), do: []

  def desired(daemon) do
    Repo.all(
      from m in ProjectLocation,
        where:
          m.user_id == ^daemon.user_id and m.location_id == ^daemon.location_id and m.enabled,
        select: %{project_id: m.project_id, generation: m.generation, sequence: m.sequence},
        order_by: m.project_id
    )
  end

  @spec set(binary(), binary(), binary(), boolean()) ::
          {:ok, ProjectLocation.t()} | {:error, term()}
  def set(user_id, project_id, location_id, enabled) do
    Repo.transact(fn ->
      with %Project{} <-
             Repo.one(
               from p in Project,
                 where: p.user_id == ^user_id and p.id == ^project_id,
                 lock: "FOR UPDATE"
             ),
           %Daemon{} <-
             Repo.one(
               from d in Daemon,
                 where:
                   d.user_id == ^user_id and d.location_id == ^location_id and
                     d.status == "active",
                 lock: "FOR KEY SHARE"
             ) do
        change_membership(user_id, project_id, location_id, enabled)
      else
        nil -> {:error, "Project or location unavailable"}
      end
    end)
  end

  defp change_membership(user_id, project_id, location_id, enabled) do
    case locked(user_id, project_id, location_id) do
      nil ->
        Repo.insert(%ProjectLocation{
          user_id: user_id,
          project_id: project_id,
          location_id: location_id,
          enabled: enabled,
          generation: Ecto.UUID.generate()
        })

      %{enabled: ^enabled} = row ->
        {:ok, row}

      row ->
        Repo.update(
          Ecto.Changeset.change(row,
            enabled: enabled,
            generation: Ecto.UUID.generate(),
            ready: nil,
            revision: nil,
            sequence: nil,
            reported_at: nil
          )
        )
    end
  end

  defp locked(user_id, project_id, location_id) do
    Repo.one(
      from m in ProjectLocation,
        where:
          m.user_id == ^user_id and m.project_id == ^project_id and m.location_id == ^location_id,
        lock: "FOR UPDATE"
    )
  end

  @spec observe(Daemon.t(), binary(), binary(), map()) ::
          {:ok, ProjectLocation.t()} | {:error, term()}
  def observe(daemon, project_id, generation, observation) do
    Repo.transact(fn ->
      case locked(daemon.user_id, project_id, daemon.location_id) do
        %{enabled: true, generation: ^generation} = row -> apply_report(row, observation)
        _ -> {:error, :stale}
      end
    end)
  end

  defp apply_report(row, observation) do
    cond do
      is_nil(row.sequence) or observation.sequence > row.sequence ->
        Repo.update(
          Ecto.Changeset.change(row, Map.put(observation, :reported_at, DateTime.utc_now()))
        )

      Map.take(row, Map.keys(observation)) == observation ->
        {:ok, row}

      true ->
        {:error, :stale}
    end
  end

  @spec candidates(Ecto.Query.t(), binary()) :: Ecto.Query.t()
  def candidates(query, project_id) do
    cutoff = freshness_cutoff()

    query
    |> join(:inner, [d], p in Project, on: p.user_id == d.user_id and p.id == ^project_id)
    |> join_checkouts()
    |> where(
      [_, p, m, c, i],
      p.require_capabilities or not p.require_locations or checkout_ready(m, c, i, ^cutoff)
    )
    |> select([d, p, m, c, i], {d, p.require_capabilities, checkout_ready(m, c, i, ^cutoff)})
  end

  @doc "Commit of the daemon's enabled checkout, when its latest report is fresh and ready."
  @spec ready_revision(Daemon.t(), binary()) :: String.t() | nil
  def ready_revision(%Daemon{location_id: nil}, _project_id), do: nil

  def ready_revision(daemon, project_id) do
    cutoff = freshness_cutoff()

    daemon.user_id
    |> owned()
    |> where([m], m.project_id == ^project_id and m.location_id == ^daemon.location_id)
    |> where([m], m.enabled and m.ready and m.reported_at > ^cutoff)
    |> select([m], m.revision)
    |> Repo.one()
  end

  defp join_checkouts(query) do
    from [d, p] in query,
      left_join: m in ProjectLocation,
      on: m.project_id == p.id and m.location_id == d.location_id,
      left_join: c in ProjectCheckout,
      on: c.project_id == p.id and c.location_id == d.location_id,
      left_join: i in CheckoutInventory,
      on: i.user_id == d.user_id and i.location_id == d.location_id
  end

  defp freshness_cutoff, do: DateTime.add(DateTime.utc_now(), -@fresh_seconds)

  @doc "Current API token, workspace owner and enabled membership in a single snapshot."
  @spec read_owner(binary(), binary(), binary(), binary(), binary()) ::
          {binary(), binary(), TaskWorkspace.t()} | nil
  def read_owner(user, token, project, task, location) do
    Repo.one(
      from t in Task,
        join: a in ApiToken,
        on: a.user_id == t.user_id,
        join: p in Project,
        on: p.id == t.project_id,
        join: d in Daemon,
        on: d.id == t.workspace_daemon_id,
        join: m in ProjectLocation,
        on: m.project_id == p.id and m.location_id == d.location_id,
        where: a.id == ^token,
        where: is_nil(a.expires_at) or a.expires_at > ^DateTime.utc_now(),
        where: t.id == ^task and p.id == ^project and d.location_id == ^location,
        where:
          t.user_id == ^user and p.user_id == ^user and d.user_id == ^user and
            m.user_id == ^user,
        where: d.status == "active" and m.enabled,
        select: {d.id, m.generation, t.workspace}
    )
  end
end
