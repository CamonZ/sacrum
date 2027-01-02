defmodule Sacrum.Repo.ProjectRepositories do
  @moduledoc """
  Declared repositories and the placement policies that reference them.

  Policies hold repository IDs inside a document, so every write that could
  break a reference holds the project's row lock.
  """
  import Ecto.Query
  alias Ecto.Changeset
  alias Sacrum.Repo

  alias Sacrum.Repo.Schemas.{
    CheckoutInventory,
    Daemon,
    PlacementPolicy,
    Project,
    ProjectRepository,
    RepositoryCheckout,
    Task,
    TaskRun
  }

  alias Sacrum.TaskRuns.Status

  @max_repositories 100

  @typedoc "What one location last reported about one repository."
  @type observation :: %{
          location_id: binary(),
          discovery: :unknown | :present | :absent,
          readiness: :unknown | :stale | :not_ready | :ready,
          revision: String.t() | nil,
          reported_at: DateTime.t() | nil,
          expires_at: DateTime.t() | nil
        }

  @type rejection :: :not_found | :workspace_locked | String.t() | Changeset.t()

  @spec by_project(binary(), [binary()]) :: %{binary() => [ProjectRepository.t()]}
  def by_project(user_id, project_ids) do
    repositories =
      from r in ProjectRepository,
        where: r.user_id == ^user_id and r.project_id in ^project_ids,
        order_by: [r.name, r.id]

    Enum.group_by(Repo.all(repositories), & &1.project_id)
  end

  @doc "One observation per repository for each of the account's locations."
  @spec observations(binary(), [binary()]) :: %{binary() => [observation()]}
  def observations(user_id, repository_ids) do
    now = DateTime.utc_now()

    rows =
      from r in ProjectRepository,
        join: d in Daemon,
        on: d.user_id == r.user_id and not is_nil(d.location_id),
        left_join: i in CheckoutInventory,
        on: i.user_id == d.user_id and i.location_id == d.location_id,
        left_join: c in RepositoryCheckout,
        on: c.repository_id == r.id and c.location_id == d.location_id,
        where: r.user_id == ^user_id and r.id in ^repository_ids,
        order_by: d.location_id,
        select: {r.id, d.location_id, i.repositories_expire_at, c}

    Enum.group_by(Repo.all(rows), &elem(&1, 0), &observation(&1, now))
  end

  defp observation({_, location_id, complete_until, nil}, now) do
    absent? = complete_until != nil and DateTime.before?(now, complete_until)

    %{
      location_id: location_id,
      discovery: if(absent?, do: :absent, else: :unknown),
      readiness: :unknown,
      revision: nil,
      reported_at: nil,
      expires_at: nil
    }
  end

  defp observation({_, location_id, _, checkout}, now) do
    checkout
    |> Map.take([:revision, :reported_at, :expires_at])
    |> Map.merge(%{
      location_id: location_id,
      discovery: :present,
      readiness: readiness(checkout, DateTime.before?(now, checkout.expires_at))
    })
  end

  defp readiness(_, false), do: :stale
  defp readiness(%{ready: nil}, _), do: :unknown
  defp readiness(%{ready: true}, _), do: :ready
  defp readiness(%{ready: false}, _), do: :not_ready

  @spec create(binary(), binary(), map()) ::
          {:ok, ProjectRepository.t()} | {:error, rejection()}
  def create(user_id, project_id, attrs) do
    with_project(user_id, project_id, fn project ->
      if Repo.aggregate(declared(project), :count) < @max_repositories do
        %ProjectRepository{user_id: user_id, project_id: project.id}
        |> ProjectRepository.changeset(attrs)
        |> Repo.insert()
      else
        {:error, "a project can declare at most #{@max_repositories} repositories"}
      end
    end)
  end

  @doc "Updates a repository. A new origin discards what machines reported for the old one."
  @spec update(binary(), binary(), map()) :: {:ok, ProjectRepository.t()} | {:error, rejection()}
  def update(user_id, id, attrs) do
    with_repository(user_id, id, fn repository, _project ->
      changeset = ProjectRepository.changeset(repository, attrs)

      with {:ok, updated} <- Repo.update(changeset) do
        discard_observations(changeset)
        {:ok, updated}
      end
    end)
  end

  defp discard_observations(%{changes: %{origin: _}, data: %{id: id}}),
    do: Repo.delete_all(from c in RepositoryCheckout, where: c.repository_id == ^id)

  defp discard_observations(_), do: :ok

  @doc "Deletes a repository unless a policy still requires it."
  @spec delete(binary(), binary()) :: {:ok, ProjectRepository.t()} | {:error, rejection()}
  def delete(user_id, id) do
    with_repository(user_id, id, fn repository, project ->
      if required?(project, repository.id),
        do: {:error, "repository is required by the project policy or a ticket"},
        else: Repo.delete(repository)
    end)
  end

  @doc "The project's current defaults combined with the ticket's additions. Empty without either."
  @spec effective_policy(Task.t()) :: PlacementPolicy.t()
  def effective_policy(%Task{} = task) do
    defaults =
      Repo.one(
        from p in Project,
          where: p.id == ^task.project_id and p.user_id == ^task.user_id,
          select: p.placement_policy
      )

    PlacementPolicy.merge(defaults, task.placement_additions) || %PlacementPolicy{}
  end

  @spec put_policy(binary(), binary(), PlacementPolicy.t() | nil) ::
          {:ok, Project.t()} | {:error, rejection()}
  def put_policy(user_id, project_id, policy) do
    with_project(user_id, project_id, fn project ->
      with :ok <- known_repositories(project, policy) do
        project
        |> Changeset.change()
        |> Changeset.put_embed(:placement_policy, policy)
        |> Repo.update()
      end
    end)
  end

  @doc "Replaces a ticket's additions. An active run keeps the ones it started with."
  @spec put_additions(binary(), binary(), PlacementPolicy.t() | nil) ::
          {:ok, Task.t()} | {:error, rejection()}
  def put_additions(user_id, task_id, additions) do
    with_project(user_id, project_of(Task, user_id, task_id), fn project ->
      with %Task{} = task <- lock_task(user_id, task_id),
           :ok <- idle(task),
           :ok <- known_repositories(project, additions) do
        task
        |> Changeset.change()
        |> Changeset.put_embed(:placement_additions, additions)
        |> Repo.update()
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp with_repository(user_id, id, write) do
    with_project(user_id, project_of(ProjectRepository, user_id, id), fn project ->
      case Repo.get_by(ProjectRepository, id: id, user_id: user_id) do
        nil -> {:error, :not_found}
        repository -> write.(repository, project)
      end
    end)
  end

  defp with_project(_, nil, _), do: {:error, :not_found}

  defp with_project(user_id, project_id, write) do
    Repo.transact(fn ->
      query =
        from p in Project,
          where: p.user_id == ^user_id and p.id == ^project_id,
          lock: "FOR NO KEY UPDATE"

      case Repo.one(query) do
        nil -> {:error, :not_found}
        project -> write.(project)
      end
    end)
  end

  defp project_of(schema, user_id, id) do
    Repo.one(from r in schema, where: r.id == ^id and r.user_id == ^user_id, select: r.project_id)
  end

  defp lock_task(user_id, id) do
    Repo.one(from t in Task, where: t.id == ^id and t.user_id == ^user_id, lock: "FOR UPDATE")
  end

  defp idle(task) do
    active =
      from r in TaskRun, where: r.task_id == ^task.id and r.status in ^Status.active_statuses()

    if Repo.exists?(active), do: {:error, :workspace_locked}, else: :ok
  end

  defp known_repositories(_, nil), do: :ok

  defp known_repositories(project, %{repository_ids: ids}) do
    known = Repo.all(from r in declared(project), where: r.id in ^ids, select: r.id)

    case ids -- known do
      [] -> :ok
      unknown -> {:error, "unknown repositories: #{Enum.join(unknown, ", ")}"}
    end
  end

  defp required?(%{placement_policy: policy} = project, id) do
    (policy != nil and id in policy.repository_ids) or
      Repo.exists?(
        from t in Task,
          where: t.project_id == ^project.id,
          where: fragment("?->'repository_ids' \\? ?", t.placement_additions, ^id)
      )
  end

  defp declared(project), do: from(r in ProjectRepository, where: r.project_id == ^project.id)
end
