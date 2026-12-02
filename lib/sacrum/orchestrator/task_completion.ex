defmodule Sacrum.Orchestrator.TaskCompletion do
  @moduledoc "Completes a task and its run atomically and exposes destination-step decisions."

  alias Ecto.Multi
  alias Sacrum.Orchestrator.FSMData
  alias Sacrum.Orchestrator.TaskCompletion.{Commits, Decision}
  alias Sacrum.Repo

  @spec handle_completion(FSMData.t()) ::
          {:ok, :completed, FSMData.t()} | {:error, term()}
  def handle_completion(%FSMData{} = data) do
    Multi.new()
    |> Commits.complete(data, DateTime.utc_now())
    |> Repo.transaction()
    |> case do
      {:ok, %{task: task}} -> {:ok, :completed, %{data | task: task}}
      {:error, _operation, reason, _changes} -> {:error, reason}
    end
  end

  defdelegate next_state_decision(id, graph), to: Decision
  defdelegate to_fsm_transition(decision, data), to: Decision
  defdelegate run_boundary_attrs(id), to: Decision
  defdelegate finish_step_completed_attrs(id), to: Decision
  defdelegate completion_changeset(task, now \\ DateTime.utc_now()), to: Decision

  @spec determine_next_state(binary() | nil, FSMData.t()) ::
          {:next_state, :awaiting_execution | :failed, FSMData.t()}
          | {:stop, :normal, FSMData.t()}
  def determine_next_state(id, data),
    do: id |> Decision.next_state_decision(data) |> Decision.to_fsm_transition(data)
end
