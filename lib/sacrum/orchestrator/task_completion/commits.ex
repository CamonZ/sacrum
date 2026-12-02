defmodule Sacrum.Orchestrator.TaskCompletion.Commits do
  @moduledoc "Composes task and run completion writes into the caller's transaction."

  alias Ecto.Multi
  alias Sacrum.Orchestrator.{FSMData, TaskCompletion.Decision}
  alias Sacrum.Orchestrator.TaskRuns.{Lookup, StateTransitions}

  alias Sacrum.Repo.Schemas.TaskRun

  @spec complete(Multi.t(), FSMData.t(), DateTime.t()) :: Multi.t()
  def complete(multi, data, now) do
    multi
    |> append_run_update(data, %{outcome_kind: "completed"}, now)
    |> Multi.update(:task, Decision.completion_changeset(data.task, now))
  end

  @spec apply_decision(Multi.t(), FSMData.t(), Decision.decision(), DateTime.t()) :: Multi.t()
  def apply_decision(multi, data, decision, now \\ DateTime.utc_now())

  def apply_decision(multi, data, {:stop, :normal, attrs}, now),
    do: append_run_update(multi, data, attrs, now)

  def apply_decision(multi, _data, _decision, _now), do: multi

  defp append_run_update(multi, %{task_run_id: id}, attrs, now) when is_binary(id) do
    multi
    |> Multi.run(:completion_run, fn _, _ -> Lookup.fetch_locked(id) end)
    |> Multi.update(:task_run, fn %{completion_run: run} ->
      terminal_changeset(run, attrs, now)
    end)
  end

  defp append_run_update(multi, _data, _attrs, _now), do: multi

  @spec terminal_changeset(TaskRun.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def terminal_changeset(run, %{outcome_kind: "run_boundary"} = attrs, now),
    do: StateTransitions.run_boundary_changeset(run, attrs, now)

  def terminal_changeset(run, attrs, now),
    do: StateTransitions.completed_changeset(run, attrs, now)
end
