defmodule Sacrum.Orchestrator.Routing.RouteRecovery do
  @moduledoc """
  Restores `pending_handoff` and `pending_session` from the TaskRun cursor
  when the orchestrator restarts between advancing the task and dispatching
  its current step.

  A committed deterministic route audit supplies both. Any other completed
  cursor supplies the session directive of the step transition from the
  cursor's step to the current step, if it carries one.

  An empty cursor leaves FSM data unchanged. Missing runs and invalid audits
  propagate their failure reason.
  """

  alias Sacrum.Orchestrator.Routing.{RouteAudit, RouteProvenance}
  alias Sacrum.Orchestrator.WorkflowGraph

  alias Sacrum.Routing.SessionDirective

  @type error ::
          RouteProvenance.error()
          | Jason.DecodeError.t()
          | :invalid_transition_result
          | :route_destination_mismatch
          | :invalid_route_handoff
          | SessionDirective.invalid()

  @doc """
  Returns FSM data with the persisted handoff and session directive when the
  TaskRun cursor is a committed local route decision, and with the traversed
  step transition's session directive when it is another completed step.
  """
  @spec restore(map()) :: {:ok, map()} | {:error, error()}
  def restore(data) do
    case RouteProvenance.fetch_completed_cursor(data) do
      {:ok, {_task_run, execution}} ->
        if RouteAudit.deterministic?(execution),
          do: restore_deterministic(data, execution),
          else: restore_transition_session(data, execution)

      {:error, reason}
      when reason in [
             :route_provenance_missing_cursor,
             :route_provenance_cursor_execution_not_found
           ] ->
        {:ok, data}

      {:error, _} = error ->
        error
    end
  end

  # A directive already held in memory came from the same edge.
  defp restore_transition_session(%{pending_session: nil} = data, %{step_id: step_id})
       when is_binary(step_id) do
    with {:ok, session} <-
           WorkflowGraph.transition_session(data, step_id, data.task.current_step_id) do
      {:ok, %{data | pending_session: session}}
    end
  end

  defp restore_transition_session(data, _execution), do: {:ok, data}

  defp restore_deterministic(data, execution) do
    with :ok <- validate_destination(execution, data.task),
         {:ok, handoff} <- fetch_handoff(execution),
         {:ok, session} <- RouteAudit.extract_session(execution) do
      {:ok, %{data | pending_handoff: handoff, pending_session: session}}
    end
  end

  defp fetch_handoff(%{handoff: handoff}) when is_map(handoff) or is_nil(handoff),
    do: {:ok, handoff}

  defp fetch_handoff(_execution), do: {:error, :invalid_route_handoff}

  defp validate_destination(execution, task) do
    with {:ok, destination} <-
           RouteAudit.decode_transition_result(execution.transition_result) do
      if destination_matches_task?(destination, execution, task),
        do: :ok,
        else: {:error, :route_destination_mismatch}
    end
  end

  defp destination_matches_task?(%{type: :intra_workflow, step_id: destination}, execution, task) do
    destination == task.current_step_id and execution.workflow_id == task.workflow_id
  end

  defp destination_matches_task?(
         %{type: :inter_workflow, workflow_id: destination},
         _execution,
         task
       ) do
    destination == task.workflow_id
  end
end
