defmodule Sacrum.TaskRuns.AdmissionReason do
  @moduledoc """
  Category and operator guidance for every reason a TaskRun is not admitted.

  Owner conflicts last until an operator changes an assignment. Every other
  category can clear by itself, so recovery keeps checking it.
  """

  @type category ::
          :dependency | :owner_conflict | :missing_evidence | :health | :capacity | :internal

  @reasons %{
    "blocked" => {:dependency, "Complete the blocking tasks"},
    "child_daemon_conflict" =>
      {:owner_conflict,
       "Stop this run and start the task on its own at its assigned location, or move its workspace to the expected location first"},
    "pinned_location_conflict" =>
      {:owner_conflict,
       "Stop this run and start the task on its own at its pinned location, or clear the pin first"},
    "workspace_locked" =>
      {:owner_conflict, "Stop this run and start the task again at its current location"},
    "workspace_required" =>
      {:owner_conflict, "Assign a workspace to the task that owns this run's location"},
    "daemon_not_enrolled" => {:owner_conflict, "Enroll the expected daemon again"},
    "daemon_not_found" =>
      {:owner_conflict, "Stop this run and assign the workspace to an enrolled daemon"},
    "checkout_not_ready" =>
      {:missing_evidence, "Enable the project location and report a fresh, ready checkout"},
    "resources_unknown" =>
      {:missing_evidence, "Send a resource report from the daemon at least every 90 seconds"},
    "missing_capability" =>
      {:missing_evidence,
       "Check the location OS, tools, harnesses and inference providers against the task requirements"},
    "missing_execution_profile" =>
      {:missing_evidence,
       "Make the provider, harness and model of each blocking step available on the location, or change the step"},
    "placement_policy_unmet" =>
      {:missing_evidence,
       "Check out the repositories and provide the capabilities listed as unmet, or change the placement policy"},
    "dependency_inputs_unavailable" =>
      {:missing_evidence,
       "Run the task where its dependency's work is, publish that work and make the commit available on this location, attach the missing artifact, or mark the dependency as control only"},
    "daemon_unavailable" => {:health, "Connect a daemon that can take this task"},
    "location_offline" => {:health, "Reconnect the daemon and send a fresh report"},
    "location_draining" => {:health, "Stop draining the location before scheduling new work"},
    "location_degraded" => {:health, "Report healthy capabilities before scheduling work"},
    "location_saturated" =>
      {:capacity, "Wait for a free execution slot or increase the daemon limit"},
    "insufficient_resources" =>
      {:capacity,
       "Wait for reserved resources to be released or lower the task's resource requests"}
  }

  @internal {:internal, "Check the server log for this run"}

  @spec category(String.t()) :: category()
  def category(code), do: @reasons |> Map.get(code, @internal) |> elem(0)

  @spec next_action(String.t()) :: String.t()
  def next_action(code), do: @reasons |> Map.get(code, @internal) |> elem(1)

  @doc "False when only a changed assignment or an operator retry can help."
  @spec automatic_retry?(String.t()) :: boolean()
  def automatic_retry?(code), do: category(code) != :owner_conflict
end
