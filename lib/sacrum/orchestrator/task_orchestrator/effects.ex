defmodule Sacrum.Orchestrator.TaskOrchestrator.Effects do
  @moduledoc """
  Interprets ordered workflow effects. Observations from storage and admission
  return to the pure machine before remaining post-commit effects run.
  """

  require Logger

  alias Sacrum.Orchestrator.{
    EntrySession,
    ExecutionDispatcher,
    ExecutionEvents,
    ExecutionPool,
    FSMData,
    Retry,
    Scheduler,
    TaskCompletion,
    WorkflowGraph
  }

  alias Sacrum.Orchestrator.Routing.{HumanInput, RouteRecovery, RouteStep, WaitChildren}
  alias Sacrum.Orchestrator.TaskCompletion.Decision
  alias Sacrum.Orchestrator.TaskOrchestrator.{Commits, Transitions}
  alias Sacrum.Orchestrator.TaskRuns.Failure
  alias Sacrum.Repo.Tasks
  alias Sacrum.Routing.RouteMode
  alias Sacrum.Tasks.Placement

  @spec run(Transitions.result()) :: {atom(), FSMData.t(), list()}
  def run(result), do: interpret(result, [])

  defp interpret({state, data, []}, actions), do: {state, data, Enum.reverse(actions)}

  defp interpret({state, data, [{:state_timeout, _, _} = timeout | rest]}, actions),
    do: interpret({state, data, rest}, [timeout | actions])

  defp interpret({state, data, [effect | rest]}, actions) do
    case perform(effect, data) do
      :ok ->
        interpret({state, data, rest}, actions)

      {:data, data} ->
        interpret({state, data, rest}, actions)

      {event, updated, after_effects} ->
        {next, updated, effects} = Transitions.handle(state, event, updated)
        interpret({next, updated, effects ++ after_effects ++ rest}, actions)
    end
  end

  defp perform({:release_slot, id}, _), do: ExecutionPool.release_slot(id)
  defp perform({:release_task_group, id}, _), do: ExecutionPool.release_task_group(id)
  defp perform({:unsubscribe, id}, _), do: ExecutionEvents.unsubscribe(id)
  defp perform({:schedule_children, children}, _), do: WaitChildren.schedule_children(children)

  defp perform({:notify_task_completed, id}, _) do
    case Scheduler.notify_task_completed(id, %{status: "completed"}) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Could not notify completion for task #{id}: #{inspect(reason)}")
    end
  end

  defp perform({:mark_failed, previous}, data) do
    Logger.error(
      "[TaskOrchestrator:#{data.task.id}] failed from #{previous}: #{inspect(data.failure)}"
    )

    record_failure(data, previous)
  end

  defp perform(:load_workflow, data) do
    with {:ok, data} <- EntrySession.seed(data),
         {:ok, graph} <- WorkflowGraph.load_validated_workflow_and_graph(data.user_id, data.task) do
      {:loaded, WorkflowGraph.install(data, graph), []}
    else
      {:error, {:invalid_session_directive, _} = reason} ->
        {{:error, {:dispatch_failed, reason}}, data, []}

      {:error, _} = error ->
        {error, data, []}
    end
  end

  defp perform(:finish, data) do
    case TaskCompletion.handle_completion(data) do
      {:ok, :completed, updated} -> {:finished, updated, []}
      {:error, _} = error -> {error, data, []}
    end
  end

  defp perform(:restore, data) do
    case RouteRecovery.restore(data) do
      {:ok, restored} -> {{:resume, resume_reason(restored)}, restored, []}
      {:error, _} = error -> {error, data, []}
    end
  end

  defp perform({:evaluate_retry, id}, data), do: {Retry.decision(id, data), data, []}

  defp perform({:wait_children, attempt}, data) do
    {outcome, updated, effects} = WaitChildren.handle_wait_children_entry(data)
    {{:wait_children, outcome, attempt}, updated, effects}
  end

  defp perform({:human_input, step}, data) do
    case Tasks.get_for_rendering(data.task.id) do
      {:ok, task} ->
        {outcome, updated, effects} = HumanInput.handle_entry(%{data | task: task}, task, step)
        {{:human_input, outcome}, updated, effects}

      {:error, _} = error ->
        {error, data, []}
    end
  end

  defp perform({:route, step}, data) do
    case RouteMode.routing_mode(step) do
      {:ok, {:deterministic, program}} ->
        {decision, updated, effects} =
          RouteStep.handle_deterministic_route_step(data, step, program)

        {{:route, decision}, updated, effects}

      {:error, _} = error ->
        {error, data, []}
    end
  end

  defp perform({:advance, step}, data) do
    with {:ok, target} <- target(data, step.id),
         {:ok, session} <- WorkflowGraph.transition_session(data, step.id, target),
         decision = Decision.next_state_decision(target, data),
         {:ok, changes} <- Commits.advance(data, step, target, decision) do
      {{:advanced, changes, session, decision}, data, []}
    else
      {:error, :stale_cursor} -> {:stale_cursor, data, []}
      {:error, _} = error -> {error, data, []}
    end
  end

  defp perform(:bypass_stop, data) do
    id = data.task.current_step_id

    with {:ok, target} <- target(data, id),
         {:ok, session} <- EntrySession.stop_bypass(data, id, target),
         {:ok, changes} <- Commits.bypass_stop(data, target, session) do
      {:bypassed,
       %{
         data
         | task: changes.task,
           task_run: Map.get(changes, :task_run, data.task_run),
           pending_session: session
       }, []}
    else
      {:error, _} = error -> {error, data, []}
    end
  end

  defp perform(:request_slot, data) do
    opts =
      execution_slot_options(data) ++
        [
          daemon_id: data.daemon_id,
          daemon_max_concurrency: data.daemon_max_concurrency,
          resources: Placement.reservation(data.task),
          attempt_id: attempt_id(data.current_execution),
          execution_id: data.current_execution_id
        ]

    {:data, %{data | slot_request: ExecutionPool.request_slot_async(self(), opts)}}
  end

  defp perform({:dispatch, step}, data) do
    with {:ok, task} <- Tasks.get_for_rendering(data.task.id),
         {:ok, action, execution} <-
           ExecutionDispatcher.reserve(task, step, data.task_run, data.pending_handoff,
             reuse_active: true,
             slot_id: data.slot_id,
             session: data.pending_session
           ),
         {:ok, current} <- ExecutionEvents.subscribe_current(execution.id) do
      updated = %{
        data
        | task: task,
          subscription: current.id,
          current_execution: current,
          current_execution_id: current.id,
          task_run: %{data.task_run | latest_step_execution_id: current.id},
          pending_handoff: nil,
          pending_session: nil
      }

      case ExecutionDispatcher.deliver(action, task, step, current, data.task_run) do
        {:ok, execution} -> {{:execution, execution.id, execution.status}, updated, []}
        {:failed_run, _} = failure -> {failure, updated, []}
        {:error, reason} -> dispatch_error(reason, updated)
      end
    else
      {:error, reason} -> dispatch_error(reason, data)
    end
  end

  defp dispatch_error(:stale_dispatch, data), do: {:stale_dispatch, data, []}
  defp dispatch_error(reason, data), do: {{:error, {:dispatch_failed, reason}}, data, []}

  defp target(data, step_id),
    do:
      WorkflowGraph.select_single_transition(
        WorkflowGraph.get_outgoing_transitions(data, step_id)
      )

  defp resume_reason(data) do
    case {data.steps[data.task.current_step_id], data.current_execution} do
      {%{step_type: :wait_children}, _} -> WaitChildren.resume_reason(data)
      {_, %{status: "completed", advanced_at: nil}} -> :completed_cursor
      {_, %{status: "waiting", step_type: :human_input}} -> :human_input_waiting
      _ -> :fresh
    end
  end

  defp attempt_id(%{id: id, status: status}) when status in ["queued", "started", "in_progress"],
    do: id

  defp attempt_id(_), do: Ecto.UUID.generate()

  defp execution_slot_options(%{
         concurrency_scope: %{task_group_id: nil, id: id, max_concurrency: limit}
       }),
       do: [task_group_id: nil, root_task_run_id: id, max_concurrency: limit]

  defp execution_slot_options(%{concurrency_scope: %{id: id, max_concurrency: limit}})
       when is_integer(limit) and limit > 0,
       do: [task_group_id: id, root_task_run_id: id, max_concurrency: limit]

  defp execution_slot_options(%{concurrency_scope: %{id: id}}), do: [task_group_id: id]

  defp record_failure(%{failure: {:execution_failure, _, _, _, _} = failure} = data, _),
    do: Retry.finish(data, failure)

  defp record_failure(%{task_run_id: nil}, _), do: :ok

  defp record_failure(data, previous) do
    context = %{
      task_id: data.task.id,
      current_execution_id: data.current_execution_id,
      previous_state: previous
    }

    case Failure.mark_if_active(data.task_run_id, data.failure, context) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.error("Failed to mark TaskRun failed: #{inspect(reason)}")
    end
  end
end
