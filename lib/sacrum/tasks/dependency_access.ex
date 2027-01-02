defmodule Sacrum.Tasks.DependencyAccess do
  @moduledoc """
  Decides whether one location can access what a task's dependencies produced.

  Published commits need proof from the location itself. Unpublished work exists
  only where it was done. Each missing input is described with what was found.
  """
  alias Sacrum.{DaemonConnectionRegistry, RevisionEvidence}
  alias Sacrum.Repo.{DependencyInputs, ProjectLocations}
  alias Sacrum.Repo.Schemas.Daemon

  @spec missing([DependencyInputs.input()], binary(), Daemon.t(), DateTime.t()) :: [String.t()]
  def missing(inputs, project_id, daemon, now),
    do: Enum.flat_map(inputs, &describe(&1, project_id, daemon, now))

  defp describe({:missing_artifact, blocker_id, name}, _project_id, _daemon, _now),
    do: ["task:#{blocker_id} artifact:#{name} (missing)"]

  defp describe({:local, blocker_id, producers}, _project_id, daemon, _now) do
    if Enum.all?(producers, &at?(&1, daemon)) do
      []
    else
      places = producers |> Enum.map(&place/1) |> Enum.sort() |> Enum.join(", ")
      ["task:#{blocker_id} unpublished work (on #{places})"]
    end
  end

  defp describe({:published, blocker_id, revisions}, project_id, daemon, now) do
    evidence = (DaemonConnectionRegistry.metrics(daemon.id) || %{})[:revisions]

    # Daemons that cannot report commits still prove the one they have checked out.
    checked_out = ProjectLocations.ready_revision(daemon, project_id)

    for revision <- revisions,
        revision != checked_out,
        problem = RevisionEvidence.problem(evidence, project_id, revision, now),
        do: "task:#{blocker_id} revision:#{revision} (#{problem})"
  end

  # A daemon enrolled again at the same location has the same files.
  defp at?(%{daemon_id: id}, %{id: id}), do: true
  defp at?(%{location_id: nil}, _daemon), do: false
  defp at?(%{location_id: id}, daemon), do: id == daemon.location_id

  defp place(%{location_id: id}) when is_binary(id), do: "location #{id}"
  defp place(%{daemon_id: id}) when is_binary(id), do: "daemon #{id}"
  defp place(_), do: "an unknown location"
end
