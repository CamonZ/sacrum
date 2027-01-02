defmodule Sacrum.Accounts.ProjectLocations do
  @moduledoc "Owner management and strict checkout report protocol for authenticated daemons."
  alias Sacrum.Repo.ProjectLocations

  defdelegate list(user_id, project_id), to: ProjectLocations
  defdelegate owned(user_id), to: ProjectLocations
  defdelegate availability(user_id, project_ids), to: ProjectLocations
  defdelegate set(user_id, project_id, location_id, enabled), to: ProjectLocations
  defdelegate desired(daemon), to: ProjectLocations

  @spec report(Sacrum.Repo.Schemas.Daemon.t(), term()) :: {:ok, struct()} | {:error, term()}
  def report(
        %{location_id: location} = daemon,
        %{
          "project_id" => project,
          "generation" => generation,
          "sequence" => sequence,
          "ready" => ready,
          "revision" => revision
        } = payload
      )
      when is_binary(location) and map_size(payload) == 5 and is_boolean(ready) and
             is_integer(sequence) and sequence in 1..2_147_483_647 do
    with {:ok, project} <- Ecto.UUID.cast(project),
         {:ok, generation} <- Ecto.UUID.cast(generation),
         true <- valid_revision?(ready, revision) do
      ProjectLocations.observe(daemon, project, generation, %{
        sequence: sequence,
        ready: ready,
        revision: revision
      })
    else
      _ -> {:error, :invalid_report}
    end
  end

  def report(_, _), do: {:error, :invalid_report}

  @doc "Whether the revision is a full Git object ID, or absent from a checkout that is not ready."
  @spec valid_revision?(boolean() | nil, term()) :: boolean()
  def valid_revision?(ready, nil), do: ready != true

  def valid_revision?(_, revision) when is_binary(revision),
    do: Regex.match?(~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/, revision)

  def valid_revision?(_, _), do: false
end
