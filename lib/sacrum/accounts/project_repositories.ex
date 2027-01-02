defmodule Sacrum.Accounts.ProjectRepositories do
  @moduledoc "Owner management of declared repositories and placement policies."
  alias Sacrum.Repo.ProjectRepositories
  alias Sacrum.Repo.Schemas.{PlacementPolicy, Project, Task}

  defdelegate by_project(user_id, project_ids), to: ProjectRepositories
  defdelegate observations(user_id, repository_ids), to: ProjectRepositories
  defdelegate create(user_id, project_id, attrs), to: ProjectRepositories
  defdelegate update(user_id, id, attrs), to: ProjectRepositories
  defdelegate delete(user_id, id), to: ProjectRepositories

  @doc "Replaces a project's default policy. Nil clears it."
  @spec set_policy(binary(), binary(), map() | nil) ::
          {:ok, Project.t()} | {:error, ProjectRepositories.rejection()}
  def set_policy(user_id, project_id, attrs) do
    with {:ok, policy} <- parse(attrs),
         do: ProjectRepositories.put_policy(user_id, project_id, policy)
  end

  @doc "Replaces what a ticket needs beyond its project's defaults. Nil clears it."
  @spec set_additions(binary(), binary(), map() | nil) ::
          {:ok, Task.t()} | {:error, ProjectRepositories.rejection()}
  def set_additions(user_id, task_id, attrs) do
    with {:ok, additions} <- parse(attrs),
         do: ProjectRepositories.put_additions(user_id, task_id, additions)
  end

  defp parse(nil), do: {:ok, nil}
  defp parse(attrs), do: PlacementPolicy.new(attrs)
end
