defmodule Sacrum.Tasks.LocationAdmission do
  @moduledoc "Checks live reports and ranks ready locations before the execution pool grants slots."
  alias Sacrum.{DaemonConnectionRegistry, DaemonHealth}
  alias Sacrum.Orchestrator.ExecutionPool
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Daemon, Task, WorkflowStep}
  alias Sacrum.Tasks.Resources

  @type candidate :: {Daemon.t(), boolean(), boolean() | nil}

  @typedoc "One ranked location. A nil reason means it can take the work now."
  @type decision :: %{daemon: Daemon.t(), reason: atom() | nil, unmet: [String.t()]}

  @doc "Takes the first eligible location, or the best ranked location's rejection."
  @spec choose([candidate()], Task.t(), :admission | :reserved) ::
          {:ok, Daemon.t()} | {:error, atom()}
  def choose(candidates, task, phase) do
    candidates
    |> rank(task, phase)
    |> Enum.reduce_while({:error, :daemon_unavailable}, fn
      {%{reason: nil, daemon: daemon}, _}, _ -> {:halt, {:ok, daemon}}
      {%{reason: reason}, 0}, _ -> {:cont, {:error, reason}}
      _, first_error -> {:cont, first_error}
    end)
  end

  @doc "Every location in ranked order with the reason it cannot take the work."
  @spec explain([candidate()], Task.t()) :: [decision()]
  def explain(candidates, task),
    do: candidates |> rank(task, :admission) |> Enum.map(&elem(&1, 0))

  # Lazy, so choosing a location stops checking at the first eligible one.
  defp rank([{_, true, _} | _] = candidates, task, phase) do
    task = with_step_provider(task)
    pool = ExecutionPool.pool_status()

    candidates
    |> Enum.sort_by(fn {daemon, _, ready} ->
      {ready != true, slots(pool, daemon, phase), daemon.id}
    end)
    |> Stream.map(&check(&1, task, pool, phase))
    |> Stream.with_index()
  end

  # Projects without capability admission keep their connected UUID order.
  defp rank(candidates, _, _) do
    Enum.with_index(candidates, fn {daemon, _, _}, index ->
      {%{daemon: daemon, reason: nil, unmet: []}, index}
    end)
  end

  # The granted slot is already counted once dispatch rechecks a location.
  defp slots(_, _, :reserved), do: 0
  defp slots(pool, daemon, :admission), do: Map.get(pool.in_use_by_daemon, daemon.id, 0)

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

  defp check({daemon, true, true}, task, pool, phase) do
    with [{_, %{user_id: owner, credential_id: credential, metrics: metrics}}]
         when owner == task.user_id <-
           DaemonConnectionRegistry.lookup(daemon.id),
         {:ok, %Daemon{status: "active"} = daemon, _} <-
           Repo.Daemons.revalidate_access(daemon.id, credential),
         {:ok, request} <- healthy(daemon, metrics, task.placement_requirements),
         :ok <- slot_free(daemon, slots(pool, daemon, phase)),
         :ok <-
           resources_free(
             request,
             pool.budgets[daemon.id],
             reserved(pool, daemon, request, phase)
           ) do
      decision(daemon, nil)
    else
      {:error, :invalid_credentials} -> decision(daemon, :daemon_unavailable)
      {:error, reason} -> decision(daemon, reason)
      {:error, reason, unmet} -> decision(daemon, reason, unmet)
      _ -> decision(daemon, :daemon_unavailable)
    end
  end

  defp check({daemon, _, _}, _, _, _), do: decision(daemon, :checkout_not_ready)

  defp decision(daemon, reason, unmet \\ []), do: %{daemon: daemon, reason: reason, unmet: unmet}

  defp slot_free(%{max_concurrency: limit}, used) when is_integer(limit) and used >= limit,
    do: {:error, :location_saturated}

  defp slot_free(_, _), do: :ok

  # A dispatch already holds its request, so exclude it before adding it again.
  defp reserved(pool, daemon, request, phase) do
    held = Map.get(pool.reserved, daemon.id, %{})

    case phase do
      :admission ->
        held

      :reserved ->
        Map.new(held, fn {name, n} -> {name, max(n - Map.get(request, name, 0), 0)} end)
    end
  end

  defp resources_free(request, _, _) when request == %{}, do: :ok

  defp resources_free(request, nil, _),
    do: {:error, :resources_unknown, request |> Map.keys() |> Enum.sort()}

  defp resources_free(request, budget, reserved) do
    case Resources.shortages(request, reserved, budget) do
      [] -> :ok
      names -> {:error, :insufficient_resources, names}
    end
  end

  defp healthy(daemon, metrics, requirements) do
    health = DaemonHealth.derive(daemon, metrics, DateTime.utc_now())

    cond do
      health.connection_status != "online" ->
        {:error, :location_offline}

      metrics.capabilities["draining"] == true ->
        {:error, :location_draining}

      true ->
        capable(requirements, metrics, health.health)
    end
  end

  defp capable(requirements, metrics, health) do
    with {:ok, request, capabilities} <- Resources.split(requirements),
         true <- is_binary(metrics.os),
         [] <- Enum.reject(capabilities, &matches?(&1, metrics)),
         "healthy" <- health do
      {:ok, request}
    else
      false -> {:error, :missing_capability}
      {:error, invalid} -> {:error, :missing_capability, invalid}
      [_ | _] = unmet -> {:error, :missing_capability, unmet}
      _unhealthy -> {:error, :location_degraded}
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
