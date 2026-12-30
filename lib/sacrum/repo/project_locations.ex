defmodule Sacrum.Repo.ProjectLocations do
  @moduledoc "Serializes owner changes and daemon observations for project locations."
  import Ecto.Query
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{ApiToken, Daemon, Project, ProjectLocation, Task, TaskWorkspace}

  @fresh_seconds 300

  @spec list(binary(), binary()) :: [ProjectLocation.t()]
  def list(user_id, project_id) do
    Repo.all(
      from m in ProjectLocation,
        where: m.user_id == ^user_id and m.project_id == ^project_id,
        order_by: m.location_id
    )
  end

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
    cutoff = DateTime.add(DateTime.utc_now(), -@fresh_seconds)

    from d in query,
      join: p in Project,
      on: p.user_id == d.user_id and p.id == ^project_id,
      left_join: m in ProjectLocation,
      on: m.project_id == p.id and m.location_id == d.location_id,
      where:
        p.require_capabilities or not p.require_locations or
          (m.enabled and m.ready and m.reported_at > ^cutoff),
      select: {d, p.require_capabilities, m.enabled and m.ready and m.reported_at > ^cutoff}
  end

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
