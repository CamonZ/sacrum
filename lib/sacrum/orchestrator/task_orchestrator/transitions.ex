defmodule Sacrum.Orchestrator.TaskOrchestrator.Transitions do
  @moduledoc """
  Decisions for a single workflow visit. The caller supplies observed cursor,
  retry and contention outcomes. Each decision carries its ordered effects.
  A stopped process can resume only through a new initialization from storage.
  """

  alias Sacrum.Orchestrator.{FSMData, SessionBinding}
  alias Sacrum.Orchestrator.TaskCompletion.Decision

  @type result :: {atom(), FSMData.t(), list()}

  @spec entry(FSMData.t(), map()) :: {atom(), term()}
  def entry(%{pending_session: session} = data, %{step_type: type} = step)
      when type != :llm_inference and not is_nil(session) do
    if SessionBinding.continues?(session),
      do: {:fail, {:dispatch_failed, {:session_requires_llm_inference, step.id}}},
      else: entry(%{data | pending_session: nil}, step)
  end

  def entry(data, %{step_type: type}) when type in [:finish, :stop, :route], do: {type, data}
  def entry(data, _step), do: {:resume, data}

  @spec handle(atom(), term(), FSMData.t()) :: result()
  def handle(state, _, data) when state in [:stopped, :completed, :failed], do: {state, data, []}

  def handle(:awaiting_execution, {:resume, {:wait_children, execution}}, data),
    do:
      {:transitioning, %{data | current_execution: execution, current_execution_id: execution.id},
       []}

  def handle(:awaiting_execution, {:resume, reason}, data)
      when reason in [:children_pending, :human_input_waiting], do: leave(:stopped, data)

  def handle(:awaiting_execution, {:resume, :completed_cursor}, data),
    do: {:transitioning, data, []}

  def handle(:awaiting_execution, {:resume, :fresh}, data) do
    case data.steps[data.task.current_step_id] do
      %{step_type: type} when type in [:wait_children, :human_input] -> {:executing, data, []}
      _ -> {:awaiting_execution, data, [:request_slot]}
    end
  end

  def handle(:awaiting_execution, {:grant, ref, {:ok, slot}}, %{slot_request: ref} = data)
      when is_reference(ref), do: {:executing, %{data | slot_request: nil, slot_id: slot}, []}

  def handle(:awaiting_execution, {:grant, ref, {:error, _}}, %{slot_request: ref} = data)
      when is_reference(ref), do: {:failed, %{data | slot_request: nil}, []}

  def handle(:executing, {:execution, id, status}, %{current_execution_id: id} = data)
      when is_binary(id) do
    data =
      case data.current_execution do
        nil -> data
        execution -> %{data | current_execution: %{execution | status: status}}
      end

    case status do
      "completed" -> leave(:transitioning, data)
      "failed" -> {:executing, data, [{:evaluate_retry, id}]}
      status when status in ["cancelled", "stopped", "invalidated"] -> leave(:failed, data)
      _ -> {:executing, data, []}
    end
  end

  def handle(:executing, {:retry, delay}, data),
    do: leave(:retry_backoff, data, [{:state_timeout, delay, :retry}])

  def handle(:executing, {:retry_stopped, failure}, data),
    do: leave(:failed, %{data | failure: failure})

  def handle(:retry_backoff, :retry, data), do: {:awaiting_execution, data, []}

  def handle(:executing, {:wait_children, :retry_entry, attempt}, data) when attempt < 3,
    do:
      {:executing, data,
       [{:state_timeout, 20 * Integer.pow(2, attempt), {:wait_children, attempt + 1}}]}

  def handle(:executing, {:wait_children, result, _}, data)
      when result in [:stop_parent, :stale_cursor, :retry_entry],
      do: leave(:stopped, data)

  def handle(:executing, {:wait_children, :advance_parent, _}, data),
    do: leave(:transitioning, data)

  def handle(:executing, {:wait_children, :error_parent, _}, data), do: leave(:failed, data)
  def handle(:executing, :stale_dispatch, data), do: leave(:stopped, data)

  def handle(:transitioning, {:advanced, changes, session, decision}, data) do
    data = %{
      data
      | task: changes.task,
        task_run: Map.get(changes, :task_run, data.task_run),
        pending_session: session,
        current_execution: nil,
        current_execution_id: nil
    }

    effects =
      case decision do
        {:stop, :normal, %{outcome_kind: "completed"}} -> [{:notify_task_completed, data.task.id}]
        _ -> []
      end

    case Decision.to_fsm_transition(decision, data) do
      {:stop, :normal, data} -> leave(:stopped, data, effects)
      {:next_state, state, data} -> leave(state, data, effects)
    end
  end

  def handle(state, _event, data), do: {state, data, []}

  @spec leave(atom(), FSMData.t(), list()) :: result()
  def leave(state, data, effects \\ []) do
    cleanup =
      for {kind, id} <- [
            {:unsubscribe, Map.get(data, :subscription)},
            {:release_slot, Map.get(data, :slot_id)}
          ],
          not is_nil(id),
          do: {kind, id}

    data = if cleanup == [], do: data, else: %{data | slot_id: nil, subscription: nil}
    {state, data, cleanup ++ effects}
  end
end
