defmodule Sacrum.Orchestrator.TaskCompletion.Decision do
  @moduledoc "Pure decisions for entering a destination step and completing a task."

  alias Sacrum.Orchestrator.{FSMData, WorkflowGraph}
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Tasks.Status

  @type terminal_attrs :: %{outcome_kind: String.t(), outcome_context: map()}
  @type decision ::
          {:next_state, :awaiting_execution}
          | {:stop, :normal, terminal_attrs()}
          | {:failed, :no_current_step | {:step_not_found, binary()}}

  @spec next_state_decision(binary() | nil, FSMData.t() | WorkflowGraph.t()) :: decision()
  def next_state_decision(nil, _graph), do: {:failed, :no_current_step}

  def next_state_decision(id, %{steps: steps}) do
    case steps[id] do
      nil -> {:failed, {:step_not_found, id}}
      %{step_type: :finish} -> {:stop, :normal, finish_step_completed_attrs(id)}
      %{step_type: :stop} -> {:stop, :normal, run_boundary_attrs(id)}
      _step -> {:next_state, :awaiting_execution}
    end
  end

  @spec to_fsm_transition(decision(), FSMData.t()) ::
          {:next_state, :awaiting_execution | :failed, FSMData.t()}
          | {:stop, :normal, FSMData.t()}
  def to_fsm_transition({:failed, _reason}, data), do: {:next_state, :failed, data}
  def to_fsm_transition({:next_state, state}, data), do: {:next_state, state, data}
  def to_fsm_transition({:stop, reason, _attrs}, data), do: {:stop, reason, data}

  @spec run_boundary_attrs(binary()) :: terminal_attrs()
  def run_boundary_attrs(id), do: terminal_attrs("run_boundary", "stop_step", id)

  @spec finish_step_completed_attrs(binary()) :: terminal_attrs()
  def finish_step_completed_attrs(id), do: terminal_attrs("completed", "finish_step", id)

  # Historical consumers read step_id on stops and current_step_id on finishes.
  defp terminal_attrs(kind, reason, id) do
    %{
      outcome_kind: kind,
      outcome_context: %{"reason" => reason, "step_id" => id, "current_step_id" => id}
    }
  end

  @spec completion_changeset(Task.t(), DateTime.t()) :: Ecto.Changeset.t()
  def completion_changeset(task, now) do
    task
    |> Ecto.Changeset.change(completed_at: task.completed_at || now)
    |> Status.put_status()
  end
end
