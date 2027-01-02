defmodule Sacrum.Tasks.ExecutionCompatibility do
  @moduledoc """
  Compares the steps a task still has to run with what each daemon can launch.

  This protects execution itself, so it applies whatever the project's placement
  flags say. A daemon that never reported what it can launch keeps its earlier
  treatment: only projects that require capabilities check its provider names.
  """
  alias Sacrum.{DaemonConnectionRegistry, InferenceEvidence}
  alias Sacrum.Repo.ExecutionPaths
  alias Sacrum.Repo.Schemas.{BlockingStep, Daemon, StepExecution, Task, WorkflowStep}
  alias Sacrum.Tasks.ExecutionPath

  @unverified_rank 2

  @typedoc """
  A lower rank is a better fit. `blocking` rejects the daemon. `providers` are
  requirements that an unverified daemon does not meet.
  """
  @type fit :: %{rank: 0..3, blocking: [BlockingStep.t()], providers: [String.t()]}
  @type launching :: WorkflowStep.t() | StepExecution.t() | nil

  @doc "Fits by daemon ID. Loads no workflow when nothing would be checked."
  @spec assess([Daemon.t()], Task.t(), :admission | :reserved, launching(), boolean()) ::
          %{binary() => fit()}
  def assess(daemons, task, phase, launching, capabilities_required?) do
    now = DateTime.utc_now()
    sessions = Map.new(daemons, &{&1.id, session(&1)})
    reports = Map.new(sessions, fn {id, s} -> {id, InferenceEvidence.reported(s, now)} end)

    if capabilities_required? or Enum.any?(reports, &match?({_, {:ok, _}}, &1)) do
      path = ExecutionPaths.load(task, launching)
      dispatching? = phase == :reserved or launching != nil

      Map.new(reports, fn
        {id, {:ok, entries}} -> {id, verified(path, entries)}
        {id, _} when capabilities_required? -> {id, by_name(path, sessions[id], dispatching?)}
        {id, _} -> {id, unverified()}
      end)
    else
      Map.new(daemons, &{&1.id, unverified()})
    end
  end

  defp session(daemon) do
    case DaemonConnectionRegistry.lookup(daemon.id) do
      [{_pid, %{user_id: user_id} = session}] when user_id == daemon.user_id -> session
      _ -> nil
    end
  end

  defp verified(path, entries) do
    check = fn step ->
      if not step.launched?, do: InferenceEvidence.problem(entries, step.profile)
    end

    case ExecutionPath.assess(path, check) do
      {:none, blocking} -> %{rank: 3, blocking: blocking, providers: []}
      {:some, _} -> %{rank: 1, blocking: [], providers: []}
      {:all, _} -> %{rank: covered_rank(path), blocking: [], providers: []}
    end
  end

  # Evidence must not reorder machines for work that needs no inference.
  defp covered_rank(path),
    do: if(ExecutionPath.inference?(path), do: 0, else: @unverified_rank)

  # A dispatch has always checked only its own step here, and a miss fails the run.
  defp by_name(path, session, dispatching?) do
    path = if dispatching?, do: ExecutionPath.only_start(path), else: path
    ready = ready_providers(session)

    check = fn %{profile: profile} ->
      if profile.configured? and profile.provider not in ready, do: "missing"
    end

    case ExecutionPath.assess(path, check) do
      {:none, steps} ->
        %{unverified() | providers: steps |> Enum.map(&"provider:#{&1.provider}") |> Enum.uniq()}

      _ ->
        unverified()
    end
  end

  defp ready_providers(%{metrics: %{capabilities: %{"providers" => %{} = providers}}}),
    do: for({name, true} <- providers, do: name)

  defp ready_providers(_session), do: []

  defp unverified, do: %{rank: @unverified_rank, blocking: [], providers: []}
end
