defmodule Sacrum.Tasks.PolicyEvaluation do
  @moduledoc """
  Compares a task's effective placement policy with what one location reported.

  Anything absent, expired or unknown leaves a need unmet, and each unmet need is
  described together with what was found.
  """
  alias Sacrum.{Capabilities, CapabilityEvidence, DaemonConnectionRegistry}
  alias Sacrum.Repo.ProjectRepositories
  alias Sacrum.Repo.Schemas.{Daemon, PlacementAlternative, PlacementPolicy, Task}
  alias Sacrum.Tasks.Resources

  @typedoc "A policy with the observations of its repositories, by location."
  @type t :: %{
          project_id: binary(),
          policy: PlacementPolicy.t(),
          repositories: [{String.t(), %{binary() => ProjectRepositories.observation()}}]
        }

  @spec load(Task.t()) :: t()
  def load(%Task{} = task) do
    policy = ProjectRepositories.effective_policy(task)

    %{
      project_id: task.project_id,
      policy: policy,
      repositories: repositories(task, policy.repository_ids)
    }
  end

  defp repositories(_task, []), do: []

  defp repositories(task, ids) do
    declared = ProjectRepositories.by_project(task.user_id, [task.project_id])
    names = Map.new(Map.get(declared, task.project_id, []), &{&1.id, &1.name})
    observations = ProjectRepositories.observations(task.user_id, ids)

    for id <- ids do
      by_location = Map.new(Map.get(observations, id, []), &{&1.location_id, &1})
      {Map.get(names, id, id), by_location}
    end
  end

  @spec resources(t()) :: Resources.amounts()
  def resources(%{policy: policy}), do: policy.resources

  @doc "Describes every repository and requirement that the location does not meet."
  @spec unmet(t(), Daemon.t(), DaemonConnectionRegistry.metrics(), DateTime.t()) :: [String.t()]
  def unmet(evaluation, daemon, metrics, now) do
    unmet_repositories(evaluation.repositories, daemon.location_id) ++
      unmet_requirements(evaluation, metrics, now)
  end

  defp unmet_repositories(repositories, location_id) do
    for {name, observations} <- repositories,
        problem = repository_problem(observations[location_id]),
        do: "repository:#{name} (#{problem})"
  end

  defp repository_problem(%{readiness: :ready}), do: nil
  defp repository_problem(%{discovery: :absent}), do: "absent"
  defp repository_problem(%{readiness: readiness}), do: readiness
  defp repository_problem(nil), do: "unknown"

  defp unmet_requirements(%{policy: policy, project_id: project_id}, metrics, now) do
    evidence = applicable_evidence(metrics, project_id, now)

    for %{any_of: alternatives} <- policy.requirements,
        problems = Enum.map(alternatives, &problem(&1, metrics, evidence)),
        nil not in problems do
      alternatives
      |> Enum.zip_with(problems, &"#{label(&1)} (#{&2})")
      |> Enum.join(" or ")
    end
  end

  # An observation made inside the project, such as a toolchain override, replaces
  # the machine-wide one. Those of other projects say nothing about this one.
  defp applicable_evidence(metrics, project_id, now) do
    entries =
      case CapabilityEvidence.at(metrics[:evidence], now) do
        nil -> []
        %{entries: entries} -> entries
      end

    machine = for %{project_id: nil} = entry <- entries, do: {{entry.kind, entry.name}, entry}

    project =
      for %{project_id: ^project_id} = entry <- entries, do: {{entry.kind, entry.name}, entry}

    Map.new(machine ++ project)
  end

  defp problem(%{kind: :os, name: name}, %{os: os}, _evidence),
    do: if(String.downcase(os) != name, do: "found #{String.downcase(os)}")

  defp problem(%{kind: :provider, name: name}, metrics, _evidence),
    do: if(metrics.capabilities["providers"][name] != true, do: "missing")

  defp problem(%{kind: :harness, name: name}, metrics, _evidence),
    do: if(metrics.capabilities["harnesses"][name] != true, do: "missing")

  defp problem(%{kind: kind, name: name} = alternative, _metrics, evidence) do
    case evidence[{kind, name}] do
      nil -> "missing"
      %{status: :ready, version: version} -> version_problem(alternative, version)
      %{status: status} -> status
    end
  end

  defp version_problem(%{minimum_version: nil, below_version: nil}, _version), do: nil
  defp version_problem(_alternative, nil), do: "version unknown"

  defp version_problem(alternative, version) do
    %{minimum_version: minimum, below_version: below} = alternative

    too_old? = minimum != nil and Capabilities.compare_versions(version, minimum) == :lt
    too_new? = below != nil and Capabilities.compare_versions(version, below) != :lt

    if too_old? or too_new?, do: "found #{version}"
  end

  defp label(%PlacementAlternative{} = alternative) do
    [
      "#{alternative.kind}:#{alternative.name}",
      alternative.minimum_version && ">=#{alternative.minimum_version}",
      alternative.below_version && "<#{alternative.below_version}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end
end
