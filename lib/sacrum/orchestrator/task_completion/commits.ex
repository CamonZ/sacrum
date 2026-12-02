defmodule Sacrum.Orchestrator.TaskCompletion.Commits do
  @moduledoc "Composes task and run completion writes into the caller's transaction."

  alias Ecto.Multi
  alias Sacrum.Orchestrator.{FSMData, TaskCompletion.Decision}
  alias Sacrum.Orchestrator.TaskRuns.{Lookup, StateTransitions}

  alias Sacrum.Repo.Schemas.TaskRun

  @spec complete(Multi.t(), FSMData.t(), DateTime.t()) :: Multi.t()
  def complete(multi, data, now) do
    multi
    |> complete_run(data.task_run_id, now)
    |> Multi.update(:task, Decision.completion_changeset(data.task, now))
  end

  defp complete_run(multi, nil, _now), do: multi

  defp complete_run(multi, id, now) do
    multi
    |> Multi.run(:locked_run, fn _, _ -> Lookup.fetch_locked(id) end)
    |> Multi.update(:task_run, fn %{locked_run: run} ->
      StateTransitions.completed_changeset(run, %{outcome_kind: "completed"}, now)
    end)
  end

  @spec apply_decision(Multi.t(), TaskRun.t(), Decision.decision(), DateTime.t()) :: Multi.t()
  def apply_decision(multi, run, {:stop, :normal, attrs}, now),
    do: Multi.update(multi, :task_run, terminal_changeset(run, attrs, now))

  def apply_decision(multi, _run, _decision, _now), do: multi

  @spec terminal_changeset(TaskRun.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def terminal_changeset(run, %{outcome_kind: "run_boundary"} = attrs, now),
    do: StateTransitions.run_boundary_changeset(run, attrs, now)

  def terminal_changeset(run, attrs, now),
    do: StateTransitions.completed_changeset(run, attrs, now)
end
