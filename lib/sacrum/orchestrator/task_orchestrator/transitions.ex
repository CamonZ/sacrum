defmodule Sacrum.Orchestrator.TaskOrchestrator.Transitions do
  @moduledoc """
  Decides the next state and ordered effects of one workflow visit. Database,
  pool and daemon observations re-enter the machine as events.
  """

  alias Sacrum.Orchestrator.{FSMData, SessionBinding, WorkflowGraph}

  @type result :: {atom(), FSMData.t(), list()}

  @spec handle(atom(), term(), FSMData.t()) :: result()
  def handle(:awaiting_execution, {:grant, ref, {:ok, slot}}, %{slot_request: ref} = data)
      when is_reference(ref), do: {:executing, %{data | slot_request: nil, slot_id: slot}, []}

  # A repeated notification for our current lease conveys no new ownership.
  def handle(state, {:grant, _, {:ok, slot}}, %{slot_id: slot} = data), do: {state, data, []}
  def handle(state, {:grant, _, {:ok, slot}}, data), do: {state, data, [{:release_slot, slot}]}

  def handle(:failed, {:enter, previous}, data),
    do: leave(:stopped, data, [{:mark_failed, previous}])

  def handle(:completed, {:enter, _}, data),
    do: leave(:stopped, data, [{:notify_task_completed, data.task.id}])

  def handle(state, _, data) when state in [:stopped, :completed, :failed], do: {state, data, []}
  def handle(_, {:error, reason}, data), do: failed(data, reason)

  def handle(:initializing, :loaded, %{current_execution: %{status: status}} = data)
      when status in ["failed", "cancelled", "stopped", "invalidated"],
      do: execution_status(:initializing, data, status)

  def handle(:initializing, :loaded, data), do: {:awaiting_execution, data, []}

  def handle(:awaiting_execution, :run, data) do
    case WorkflowGraph.get_current_step(data) do
      {:ok, step} -> entry(data, step)
      {:error, reason} -> failed(data, reason)
    end
  end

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

  def handle(:awaiting_execution, {:grant, ref, {:error, reason}}, %{slot_request: ref} = data)
      when is_reference(ref), do: failed(data, reason)

  def handle(:awaiting_execution, :finished, data), do: {:completed, data, []}

  def handle(:awaiting_execution, :bypassed, data),
    do: {:awaiting_execution, data, [{:state_timeout, 0, :run}]}

  def handle(:awaiting_execution, {:route, {:next_state, :awaiting_execution}}, data),
    do: leave(:awaiting_execution, data, [{:state_timeout, 0, :run}])

  def handle(:awaiting_execution, {:route, decision}, data), do: destination(decision, data, [])

  def handle(:executing, :run, data) do
    case WorkflowGraph.get_current_step(data) do
      {:ok, %{step_type: :wait_children}} -> {:executing, data, [{:wait_children, 0}]}
      {:ok, %{step_type: :human_input} = step} -> {:executing, data, [{:human_input, step}]}
      {:ok, step} -> {:executing, data, [{:dispatch, step}]}
      {:error, reason} -> failed(data, reason)
    end
  end

  def handle(:executing, {:execution, id, status}, %{current_execution_id: id} = data)
      when is_binary(id), do: execution_status(:executing, data, status)

  def handle(state, {:retry, delay}, data) when state in [:initializing, :executing],
    do: leave(:retry_backoff, data, [{:state_timeout, delay, :retry}])

  def handle(state, {:retry_stopped, failure}, data) when state in [:initializing, :executing],
    do: failed(data, failure || :execution_failed)

  def handle(:initializing, :stale, data), do: leave(:stopped, data)
  def handle(:retry_backoff, :retry, data), do: {:awaiting_execution, data, []}

  def handle(:executing, {:wait_children, :retry_entry, attempt}, data) when attempt < 3,
    do:
      {:executing, data,
       [{:state_timeout, 20 * Integer.pow(2, attempt), {:wait_children, attempt + 1}}]}

  def handle(:executing, {:wait_children, result, _}, data)
      when result in [:stop_parent, :stale_cursor, :retry_entry], do: leave(:stopped, data)

  def handle(:executing, {:wait_children, :advance_parent, _}, data),
    do: leave(:transitioning, data)

  def handle(:executing, {:wait_children, {:error, reason}, _}, data), do: failed(data, reason)
  def handle(:executing, {:human_input, {:error, reason}}, data), do: failed(data, reason)

  def handle(:executing, {:human_input, result}, data) when result in [:parked, :stale_cursor],
    do: leave(:stopped, data)

  def handle(:executing, {:failed_run, _reason}, data), do: leave(:stopped, data)
  def handle(:executing, :stale_dispatch, data), do: leave(:stopped, data)
  def handle(:transitioning, :stale_cursor, data), do: leave(:stopped, data)

  def handle(:transitioning, :run, data) do
    case WorkflowGraph.get_current_step(data) do
      {:ok, %{step_type: type} = step}
      when type in [:llm_inference, :structured_inference, :execute, :human_input, :wait_children] ->
        {:transitioning, data, [{:advance, step}]}

      {:ok, %{step_type: type}} ->
        failed(data, {:invalid_transition_step, type})

      {:error, reason} ->
        failed(data, reason)
    end
  end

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

    destination(decision, data, effects)
  end

  def handle(state, _event, data), do: {state, data, []}

  defp destination({:failed, reason}, data, _), do: failed(data, reason)
  defp destination({:error, reason}, data, _), do: failed(data, reason)
  defp destination({:stop, :normal, _}, data, effects), do: leave(:stopped, data, effects)
  defp destination({:next_state, state}, data, effects), do: leave(state, data, effects)

  defp entry(%{pending_session: session} = data, %{step_type: type} = step)
       when type != :llm_inference and not is_nil(session) do
    if SessionBinding.continues?(session),
      do: failed(data, {:dispatch_failed, {:session_requires_llm_inference, step.id}}),
      else: entry(%{data | pending_session: nil}, step)
  end

  defp entry(data, %{step_type: :finish}), do: {:awaiting_execution, data, [:finish]}
  defp entry(data, %{step_type: :stop}), do: {:awaiting_execution, data, [:bypass_stop]}
  defp entry(data, %{step_type: :route} = step), do: {:awaiting_execution, data, [{:route, step}]}
  defp entry(data, _), do: {:awaiting_execution, data, [:restore]}

  defp execution_status(state, data, status) do
    execution = if data.current_execution, do: %{data.current_execution | status: status}
    data = %{data | current_execution: execution}

    case status do
      "completed" -> leave(:transitioning, data)
      "failed" -> {state, data, [{:evaluate_retry, data.current_execution_id}]}
      status when status in ["cancelled", "stopped", "invalidated"] -> failed(data, status)
      _ -> {state, data, []}
    end
  end

  defp failed(data, reason), do: leave(:failed, %{data | failure: reason})

  @spec leave(atom(), FSMData.t(), list()) :: result()
  def leave(state, data, effects \\ []) do
    group =
      case data do
        %{task_run_id: id, concurrency_scope: %{id: id}}
        when state in [:stopped, :failed, :completed] ->
          id

        _ ->
          nil
      end

    cleanup =
      for {kind, id} <- [
            {:unsubscribe, data.subscription},
            {:release_slot, data.slot_id},
            {:release_task_group, group}
          ],
          not is_nil(id),
          do: {kind, id}

    data = %{data | slot_id: nil, subscription: nil, slot_request: nil}
    data = if group, do: %{data | concurrency_scope: nil}, else: data
    {state, data, cleanup ++ effects}
  end
end
