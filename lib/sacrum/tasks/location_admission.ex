defmodule Sacrum.Tasks.LocationAdmission do
  @moduledoc "Checks live reports and ranks ready locations before the execution pool grants slots."
  alias Sacrum.{DaemonConnectionRegistry, DaemonHealth}
  alias Sacrum.Orchestrator.ExecutionPool
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Daemon, Task, WorkflowStep}

  @spec choose([{Daemon.t(), boolean(), boolean() | nil}], Task.t(), :admission | :reserved) ::
          {:ok, Daemon.t()} | {:error, atom()}
  def choose([], _, _), do: {:error, :daemon_unavailable}
  def choose([{daemon, false, _} | _], _, _), do: {:ok, daemon}

  def choose(candidates, task, phase) do
    task = with_step_provider(task)
    usage = if phase == :admission, do: ExecutionPool.pool_status().in_use_by_daemon, else: %{}

    candidates
    |> Enum.sort_by(fn {daemon, _, ready} ->
      {ready != true, Map.get(usage, daemon.id, 0), daemon.id}
    end)
    |> Enum.reduce_while(nil, fn candidate, first_error ->
      case check(candidate, task, usage) do
        {:ok, daemon} -> {:halt, {:ok, daemon}}
        error -> {:cont, first_error || error}
      end
    end)
  end

  defp with_step_provider(%Task{current_step_id: nil} = task), do: task

  defp with_step_provider(task) do
    step =
      Repo.get_by(WorkflowStep,
        id: task.current_step_id,
        project_id: task.project_id,
        user_id: task.user_id
      )

    case WorkflowStep.configured_provider(step) do
      nil ->
        task

      provider ->
        %{task | placement_requirements: ["provider:" <> provider | task.placement_requirements]}
    end
  end

  defp check({daemon, true, true}, task, usage) do
    with [{_, %{user_id: owner, credential_id: credential, metrics: metrics}}]
         when owner == task.user_id <-
           DaemonConnectionRegistry.lookup(daemon.id),
         {:ok, %Daemon{status: "active"} = daemon, _} <-
           Repo.Daemons.revalidate_access(daemon.id, credential),
         :ok <- healthy(daemon, metrics, task.placement_requirements) do
      if is_integer(daemon.max_concurrency) and
           Map.get(usage, daemon.id, 0) >= daemon.max_concurrency,
         do: {:error, :location_saturated},
         else: {:ok, daemon}
    else
      {:error, :invalid_credentials} -> {:error, :daemon_unavailable}
      {:error, _} = error -> error
      _ -> {:error, :daemon_unavailable}
    end
  end

  defp check(_, _, _), do: {:error, :checkout_not_ready}

  defp healthy(daemon, metrics, requirements) do
    health = DaemonHealth.derive(daemon, metrics, DateTime.utc_now())

    cond do
      health.connection_status != "online" ->
        {:error, :location_offline}

      metrics.capabilities["draining"] == true ->
        {:error, :location_draining}

      !is_binary(metrics.os) or !Enum.all?(requirements, &matches?(&1, metrics)) ->
        {:error, :missing_capability}

      health.health != "healthy" ->
        {:error, :location_degraded}

      true ->
        :ok
    end
  end

  defp matches?(requirement, metrics) do
    os = String.downcase(metrics.os)
    caps = metrics.capabilities

    case String.split(String.downcase(String.trim(requirement)), ":", parts: 2) do
      ["os", name] ->
        os == name

      ["tool", name] ->
        tool?(name, caps, os)

      ["provider", name] ->
        caps["providers"][name] == true

      ["harness", name] ->
        caps["harnesses"][name] == true

      ["xcode"] ->
        tool?("xcode", caps, os)

      [name] ->
        unqualified?(name, os, caps)

      _ ->
        false
    end
  end

  defp unqualified?(name, os, caps) do
    name == os or tool?(name, caps, os) or caps["providers"][name] == true or
      caps["harnesses"][name] == true
  end

  defp tool?("xcode", caps, os), do: os in ["macos", "darwin"] and caps["tools"]["xcode"] == true
  defp tool?(name, caps, _), do: caps["tools"][name] == true
end
