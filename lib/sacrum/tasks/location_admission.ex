defmodule Sacrum.Tasks.LocationAdmission do
  @moduledoc "Checks live reports and ranks ready locations before the execution pool grants slots."
  alias Sacrum.{DaemonConnectionRegistry, DaemonHealth}
  alias Sacrum.Orchestrator.ExecutionPool
  alias Sacrum.Repo
  alias Sacrum.Repo.DependencyInputs
  alias Sacrum.Repo.Schemas.{BlockingStep, Daemon, Task}
  alias Sacrum.Tasks.{DependencyAccess, ExecutionCompatibility, PolicyEvaluation, Resources}

  @type candidate :: {Daemon.t(), boolean(), boolean() | nil}

  @typedoc "One ranked location. A nil reason means it can take the work now."
  @type decision :: %{
          daemon: Daemon.t(),
          reason: atom() | nil,
          unmet: [String.t()],
          blocking_steps: [BlockingStep.t()]
        }

  @type rejection ::
          atom()
          | {:missing_execution_profile, [BlockingStep.t()]}
          | {:placement_policy_unmet | :dependency_inputs_unavailable, [String.t()]}

  @doc "Takes the first eligible location, or the best ranked location's rejection."
  @spec choose(
          [candidate()],
          Task.t(),
          :admission | :reserved,
          ExecutionCompatibility.launching()
        ) :: {:ok, Daemon.t()} | {:error, rejection()}
  def choose(candidates, task, phase, launching \\ nil) do
    candidates
    |> rank(task, phase, launching)
    |> Enum.reduce_while({:error, :daemon_unavailable}, fn
      {%{reason: nil, daemon: daemon}, _}, _ -> {:halt, {:ok, daemon}}
      {decision, 0}, _ -> {:cont, {:error, rejection(decision)}}
      _, first_error -> {:cont, first_error}
    end)
  end

  defp rejection(%{blocking_steps: [_ | _] = steps, reason: reason}), do: {reason, steps}

  defp rejection(%{reason: reason, unmet: unmet})
       when reason in [:placement_policy_unmet, :dependency_inputs_unavailable],
       do: {reason, unmet}

  defp rejection(%{reason: reason}), do: reason

  @doc "Every location in ranked order with the reason it cannot take the work."
  @spec explain([candidate()], Task.t()) :: [decision()]
  def explain(candidates, task),
    do: candidates |> rank(task, :admission, nil) |> Enum.map(&elem(&1, 0))

  # Lazy, so choosing a location stops checking at the first eligible one.
  defp rank([{_, true, _} | _] = candidates, task, phase, launching) do
    fits = fits(candidates, task, phase, launching, true)
    policy = PolicyEvaluation.load(task)
    pool = ExecutionPool.pool_status()
    missing = missing_inputs(candidates, task)

    candidates
    |> Enum.sort_by(fn {daemon, _, ready} ->
      {ready != true, missing[daemon.id] != [], fits[daemon.id].rank, slots(pool, daemon, phase),
       daemon.id}
    end)
    |> Stream.map(fn {daemon, _, _} = candidate ->
      check(candidate, {fits[daemon.id], missing[daemon.id]}, task, policy, pool, phase)
    end)
    |> Stream.with_index()
  end

  # Projects without capability admission keep their connected UUID order among
  # machines that fit equally well.
  defp rank(candidates, task, phase, launching) do
    fits = fits(candidates, task, phase, launching, false)
    missing = missing_inputs(candidates, task)

    candidates
    |> Enum.sort_by(fn {daemon, _, _} -> {missing[daemon.id] != [], fits[daemon.id].rank} end)
    |> Enum.with_index(fn {daemon, _, _}, index ->
      {launch_decision(daemon, fits[daemon.id], missing[daemon.id]), index}
    end)
  end

  defp missing_inputs(candidates, task) do
    inputs = DependencyInputs.pending(task)
    now = DateTime.utc_now()

    Map.new(candidates, fn {daemon, _, _} ->
      {daemon.id, DependencyAccess.missing(inputs, task.project_id, daemon, now)}
    end)
  end

  defp fits(candidates, task, phase, launching, capabilities_required?) do
    candidates
    |> Enum.map(&elem(&1, 0))
    |> ExecutionCompatibility.assess(task, phase, launching, capabilities_required?)
  end

  defp launch_decision(daemon, _fit, [_ | _] = missing),
    do: decision(daemon, :dependency_inputs_unavailable, missing)

  defp launch_decision(daemon, %{blocking: []}, []), do: decision(daemon, nil)

  defp launch_decision(daemon, %{blocking: steps}, []) do
    unmet = steps |> Enum.map(&BlockingStep.requirement/1) |> Enum.uniq()
    %{decision(daemon, :missing_execution_profile, unmet) | blocking_steps: steps}
  end

  # The granted slot is already counted once dispatch rechecks a location.
  defp slots(_, _, :reserved), do: 0
  defp slots(pool, daemon, :admission), do: Map.get(pool.in_use_by_daemon, daemon.id, 0)

  defp check({daemon, true, true}, {fit, missing}, task, policy, pool, phase) do
    with [{_, %{user_id: owner, credential_id: credential, metrics: metrics}}]
         when owner == task.user_id <-
           DaemonConnectionRegistry.lookup(daemon.id),
         {:ok, %Daemon{status: "active"} = daemon, _} <-
           Repo.Daemons.revalidate_access(daemon.id, credential),
         {:ok, request} <-
           healthy(daemon, metrics, fit.providers ++ task.placement_requirements),
         [] <- PolicyEvaluation.unmet(policy, daemon, metrics, DateTime.utc_now()),
         request = Resources.larger(request, PolicyEvaluation.resources(policy)),
         %{reason: nil} <- launch_decision(daemon, fit, missing),
         :ok <- slot_free(daemon, slots(pool, daemon, phase)),
         :ok <-
           resources_free(
             request,
             pool.budgets[daemon.id],
             reserved(pool, daemon, request, phase)
           ) do
      decision(daemon, nil)
    else
      %{reason: _} = rejected -> rejected
      [<<_::binary>> | _] = unmet -> decision(daemon, :placement_policy_unmet, unmet)
      {:error, :invalid_credentials} -> decision(daemon, :daemon_unavailable)
      {:error, reason} -> decision(daemon, reason)
      {:error, reason, unmet} -> decision(daemon, reason, unmet)
      _ -> decision(daemon, :daemon_unavailable)
    end
  end

  defp check({daemon, _, _}, _, _, _, _, _), do: decision(daemon, :checkout_not_ready)

  defp decision(daemon, reason, unmet \\ []),
    do: %{daemon: daemon, reason: reason, unmet: unmet, blocking_steps: []}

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
