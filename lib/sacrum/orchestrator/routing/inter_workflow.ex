defmodule Sacrum.Orchestrator.Routing.InterWorkflow do
  @moduledoc "Resolves a workflow hop and its entry step within the authorized destination."

  alias Sacrum.Orchestrator.FSMData
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Workflow, WorkflowStep, WorkflowTransition}

  @spec validate_destination_workflow(FSMData.t(), binary()) ::
          {:ok, Workflow.t()} | {:error, atom()}
  def validate_destination_workflow(data, workflow_id) do
    case Repo.get(Workflow, workflow_id) do
      nil ->
        {:error, :destination_workflow_not_found}

      workflow when workflow.project_id == data.project_id and workflow.user_id == data.user_id ->
        {:ok, workflow}

      _workflow ->
        {:error, :destination_workflow_cross_project_or_user}
    end
  end

  @spec fetch_workflow_transition(binary(), binary()) ::
          {:ok, WorkflowTransition.t()} | {:error, :no_workflow_transition}
  def fetch_workflow_transition(from, to) do
    case Repo.get_by(WorkflowTransition, from_workflow_id: from, to_workflow_id: to) do
      nil -> {:error, :no_workflow_transition}
      transition -> {:ok, transition}
    end
  end

  @spec resolve_target_step(Workflow.t(), binary() | nil) ::
          {:ok, WorkflowStep.t()} | {:error, atom()}
  def resolve_target_step(%Workflow{workflow_steps: steps}, target) when is_binary(target),
    do: find_step(steps, target, :target_step_not_found)

  def resolve_target_step(%Workflow{initial_step_id: id, workflow_steps: steps}, nil)
      when is_binary(id),
      do: find_step(steps, id, :initial_step_not_found)

  def resolve_target_step(%Workflow{workflow_steps: steps}, nil) do
    case Enum.min_by(steps, &{&1.step_order, &1.id}, fn -> nil end) do
      nil -> {:error, :destination_workflow_has_no_steps}
      step -> {:ok, step}
    end
  end

  defp find_step(steps, id, reason) do
    case Enum.find(steps, &(&1.id == id)) do
      nil -> {:error, reason}
      step -> {:ok, step}
    end
  end
end
