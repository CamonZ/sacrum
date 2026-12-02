defmodule Sacrum.Orchestrator.TaskOrchestrator do
  @moduledoc """
  Gen_statem for driving a task through its entire workflow lifecycle.

  States:
  - :initializing - Load workflow graph from DB, build steps/transitions maps
  - :awaiting_execution - Request pool slot, wait for grant
  - :executing - Create StepExecution, subscribe to PubSub, wait for daemon completion
  - :retry_backoff - Wait without holding a slot before retrying a failed step
  - :transitioning - Select next step, advance task, release pool slot
  - :completed - Notify scheduler, stop
  - :failed - Release pool slot, stop

  Uses handle_event_function with state_enter enabled. Enter callbacks schedule
  :state_timeout so timeout handlers do the real work and can transition states.
  Registered via TaskRegistry: {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, task_id}}
  """

  @behaviour :gen_statem

  require Logger

  alias Sacrum.Orchestrator.{
    EntrySession,
    ExecutionDispatcher,
    ExecutionEvents,
    ExecutionPool,
    FSMData,
    Retry,
    TaskCompletion,
    WorkflowGraph
  }

  alias Sacrum.Orchestrator.Routing.{HumanInput, RouteRecovery, RouteStep, WaitChildren}
  alias Sacrum.Orchestrator.TaskOrchestrator.{Bootstrap, Commits, Effects, Transitions}
  alias Sacrum.Orchestrator.TaskRuns.Failure
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Repo.Tasks
  alias Sacrum.Routing.RouteMode

  require Sacrum.Repo.Schemas.StepExecution, as: Execution

  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) do
    task_id = Keyword.fetch!(opts, :task_id)
    user_id = Keyword.fetch!(opts, :user_id)
    task_run_id = Keyword.get(opts, :task_run_id)

    :gen_statem.start_link(
      {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, task_id}},
      __MODULE__,
      {user_id, task_id, task_run_id, Keyword.get(opts, :dependent?, false)},
      []
    )
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :task_id)},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :temporary,
      shutdown: 5000
    }
  end

  @impl :gen_statem
  def callback_mode do
    [:handle_event_function, :state_enter]
  end

  @impl :gen_statem
  def init(ids), do: {:ok, :initializing, ids}

  @impl :gen_statem
  def terminate(reason, state, %FSMData{} = data) do
    {_, _, effects} = Transitions.leave(:stopped, data)
    Effects.run(effects)

    if reason not in [:normal, :shutdown] and not match?({:shutdown, _}, reason) do
      Logger.error(
        "[TaskOrchestrator:#{data.task.id}] terminate reason=#{inspect(reason)} state=#{state}"
      )

      release_task_group(data)
    end

    :ok
  end

  def terminate(_reason, _state, _ids), do: :ok

  @impl :gen_statem
  def handle_event(:enter, _, state, _)
      when state in [:initializing, :awaiting_execution, :transitioning],
      do: {:keep_state_and_data, [{:state_timeout, 0, :run}]}

  def handle_event(:enter, _, :retry_backoff, _), do: :keep_state_and_data

  def handle_event(:enter, _, :completed, data) do
    release_task_group(data)
    Effects.run([{:notify_task_completed, data.task.id}])
    {:stop, :normal, data}
  end

  def handle_event(:enter, prev, :failed, data) do
    {_, data, cleanup} = Transitions.leave(:failed, data)
    Effects.run(cleanup)
    release_task_group(data)

    case data.failure do
      {:execution_failure, _, _, _, _} = failure ->
        Retry.finish(data, failure)

      reason ->
        mark_run_failed_if_active(data, reason || :orchestrator_failed, %{previous_state: prev})
    end

    {:stop, :normal, data}
  end

  def handle_event(:state_timeout, :run, :initializing, ids) do
    case Bootstrap.load(ids) do
      {:ok, data} -> initialize_workflow(data)
      {:error, _} -> {:stop, :normal, ids}
    end
  end

  def handle_event(:enter, _, :executing, data) do
    result =
      with {:ok, task} <- Tasks.get_for_rendering(data.task.id),
           {:ok, step} <- WorkflowGraph.get_current_step(data),
           do: execute(%{data | task: task}, step)

    # State-enter callbacks cannot change state. Dispatch still completes before
    # :executing becomes observable through the system state interface.
    case result do
      {:next_state, :failed, data} -> {:keep_state, data, [{:state_timeout, 0, :fail}]}
      {:error, reason} -> {:keep_state, %{data | failure: reason}, [{:state_timeout, 0, :fail}]}
      other -> other
    end
  end

  def handle_event(:state_timeout, :fail, :executing, data), do: {:next_state, :failed, data}

  def handle_event(:state_timeout, {:wait_children, attempt}, :executing, data) do
    {outcome, data, effects} = WaitChildren.handle_wait_children_entry(data)
    Effects.run(effects)
    transition(:executing, {:wait_children, outcome, attempt}, data)
  end

  def handle_event(:state_timeout, :run, :awaiting_execution, data) do
    case WorkflowGraph.get_current_step(data) do
      {:ok, step} -> enter(Transitions.entry(data, step), data, step)
      {:error, reason} -> failed(data, reason)
    end
  end

  def handle_event(:state_timeout, :retry, :retry_backoff, data),
    do: transition(:retry_backoff, :retry, data)

  def handle_event(:state_timeout, :run, :transitioning, data) do
    with {:ok, step} <- WorkflowGraph.get_current_step(data),
         true <-
           step.step_type in [
             :llm_inference,
             :structured_inference,
             :execute,
             :human_input,
             :wait_children
           ],
         {:ok, target} <-
           WorkflowGraph.select_single_transition(
             WorkflowGraph.get_outgoing_transitions(data, step.id)
           ),
         {:ok, session} <- WorkflowGraph.transition_session(data, step.id, target),
         decision = TaskCompletion.next_state_decision(target, data),
         {:ok, changes} <- Commits.advance(data, step, target, decision) do
      transition(:transitioning, {:advanced, changes, session, decision}, data)
    else
      {:error, :stale_cursor} -> {:stop, :normal, data}
      {:error, reason} -> failed(data, reason)
      false -> failed(data, :invalid_step_type)
    end
  end

  def handle_event(
        :info,
        %Phoenix.Socket.Broadcast{event: "step_execution_status_changed", payload: payload},
        state,
        data
      ),
      do: handle_event(:info, {:step_execution_status_changed, payload}, state, data)

  def handle_event(
        :info,
        {:step_execution_status_changed, %{id: id, status: status}},
        state,
        data
      ),
      do: transition(state, {:execution, id, status}, data)

  def handle_event(:info, {:execution_slot, ref, result}, state, data),
    do: transition(state, {:grant, ref, result}, data)

  def handle_event(type, content, state, _data) do
    Logger.warning(
      "[TaskOrchestrator] Unhandled event type=#{inspect(type)} content=#{inspect(content)} state=#{state}"
    )

    :keep_state_and_data
  end

  defp execute(data, %{step_type: :wait_children}),
    do: {:keep_state, data, [{:state_timeout, 0, {:wait_children, 0}}]}

  defp execute(data, %{step_type: :human_input} = step) do
    {outcome, data, effects} = HumanInput.handle_entry(data, data.task, step)
    Effects.run(effects)
    if outcome == :error, do: {:next_state, :failed, data}, else: {:stop, :normal, data}
  end

  defp execute(data, step), do: dispatch_execution(data, data.task, step)

  defp enter({:fail, reason}, data, _step), do: failed(data, reason)
  defp enter({:stop, data}, _, _step), do: bypass_stop_step(data)
  defp enter({:route, data}, _, step), do: enter_route_step(data, step)

  defp enter({:finish, data}, _, _step) do
    case TaskCompletion.handle_completion(data) do
      {:ok, :completed, data} -> {:next_state, :completed, data}
      {:error, reason} -> failed(data, reason)
    end
  end

  defp enter({:resume, data}, _, _step) do
    case RouteRecovery.restore(data) do
      {:ok, data} -> transition(:awaiting_execution, {:resume, resume_reason(data)}, data)
      {:error, reason} -> failed(data, reason)
    end
  end

  defp initialize_workflow(data) do
    with {:ok, data} <- EntrySession.seed(data),
         {:ok, graph} <- WorkflowGraph.load_validated_workflow_and_graph(data.user_id, data.task) do
      resume_workflow(WorkflowGraph.install(data, graph))
    else
      {:error, {:invalid_session_directive, _} = reason} ->
        failed(data, {:dispatch_failed, reason})

      {:error, reason} ->
        failed(data, reason)
    end
  end

  defp resume_workflow(%{current_execution: %StepExecution{id: id, status: status}} = data)
       when status in ["failed", "cancelled", "stopped", "invalidated"] do
    case transition(:executing, {:execution, id, status}, data) do
      :keep_state_and_data -> {:stop, :normal, data}
      result -> result
    end
  end

  defp resume_workflow(data), do: {:next_state, :awaiting_execution, data}

  defp transition(state, event, data) do
    case Transitions.handle(state, event, data) do
      {_, data, [:request_slot]} ->
        request_execution_slot(data)

      {_, data, [{:evaluate_retry, id}]} ->
        case Retry.decision(id, data) do
          :stale -> :keep_state_and_data
          decision -> transition(:executing, decision, data)
        end

      {^state, ^data, []} ->
        :keep_state_and_data

      {next, updated, effects} ->
        {actions, immediate} = Enum.split_with(effects, &match?({:state_timeout, _, _}, &1))
        Effects.run(immediate)

        state_change(state, next, updated, actions)
    end
  end

  defp state_change(_, :stopped, data, []), do: {:stop, :normal, data}
  defp state_change(state, state, data, []), do: {:keep_state, data}
  defp state_change(state, state, data, actions), do: {:keep_state, data, actions}
  defp state_change(_, next, data, []), do: {:next_state, next, data}
  defp state_change(_, next, data, actions), do: {:next_state, next, data, actions}

  defp failed(data, reason) do
    Logger.error("[TaskOrchestrator:#{data.task.id}] Failed: #{inspect(reason)}")
    {:next_state, :failed, %{data | failure: reason}}
  end

  defp bypass_stop_step(data) do
    task_id = data.task.id
    stop_step_id = data.task.current_step_id
    next_transitions = WorkflowGraph.get_outgoing_transitions(data, stop_step_id)

    with {:ok, next_step_id} <- WorkflowGraph.select_single_transition(next_transitions),
         {:ok, entry_session} <- EntrySession.stop_bypass(data, stop_step_id, next_step_id),
         {:ok, %{task: updated_task}} <- Commits.bypass_stop(data, next_step_id, entry_session) do
      Logger.info(
        "[TaskOrchestrator:#{task_id}] New TaskRun bypassed stop step=#{stop_step_id} to step=#{next_step_id}"
      )

      {:keep_state, %{data | task: updated_task, pending_session: entry_session},
       [{:state_timeout, 0, :run}]}
    else
      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Failed to bypass stop step=#{stop_step_id}: #{inspect(reason)}"
        )

        {:next_state, :failed, data}
    end
  end

  @spec mark_run_failed_if_active(map(), term(), map()) :: :ok
  defp mark_run_failed_if_active(%{task_run_id: nil}, _reason, _context), do: :ok

  defp mark_run_failed_if_active(%{task_run_id: task_run_id} = data, reason, context) do
    context =
      Map.merge(
        %{
          task_id: data.task.id,
          current_execution_id: data.current_execution_id
        },
        context
      )

    case Failure.mark_if_active(task_run_id, reason, context) do
      {:ok, _task_run_or_terminal} ->
        :ok

      {:error, reason} ->
        Logger.error("[TaskOrchestrator] Failed to mark TaskRun failed: #{inspect(reason)}")
        :ok
    end
  end

  defp dispatch_execution(data, task, step) do
    case ExecutionDispatcher.create_and_dispatch(task, step, data.task_run, data.pending_handoff,
           reuse_active: true,
           session: data.pending_session,
           execution_id: Ecto.UUID.generate(),
           subscribe: &ExecutionEvents.subscribe/1,
           failure_owner: :orchestrator
         ) do
      {:ok, execution} ->
        if Execution.terminal_status(execution.status) do
          send(
            self(),
            {:step_execution_status_changed, %{id: execution.id, status: execution.status}}
          )
        end

        {:keep_state,
         %{
           data
           | subscription: execution.id,
             current_execution: execution,
             task_run: %{data.task_run | latest_step_execution_id: execution.id},
             current_execution_id: execution.id,
             pending_handoff: nil,
             pending_session: nil
         }}

      {:error, :stale_dispatch} ->
        transition(:executing, :stale_dispatch, data)

      {:error, reason} ->
        failed(data, {:dispatch_failed, reason})
    end
  end

  defp request_execution_slot(data) do
    opts =
      execution_slot_options(data) ++
        [
          daemon_id: data.daemon_id,
          daemon_max_concurrency: data.daemon_max_concurrency,
          attempt_id: next_attempt_id(data),
          execution_id: data.current_execution_id
        ]

    ref = ExecutionPool.request_slot_async(self(), opts)
    {:keep_state, %{data | slot_request: ref}}
  end

  defp enter_route_step(data, route_step) do
    case RouteMode.routing_mode(route_step) do
      {:ok, {:deterministic, program}} ->
        data
        |> RouteStep.handle_deterministic_route_step(route_step, program)
        |> schedule_deterministic_route_continuation()

      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{data.task.id}] Route step is not configured for dispatch: #{inspect(reason)}"
        )

        {:next_state, :failed, data}
    end
  end

  defp schedule_deterministic_route_continuation({:next_state, :awaiting_execution, new_data}) do
    {:keep_state, new_data, [{:state_timeout, 0, :run}]}
  end

  defp schedule_deterministic_route_continuation(transition), do: transition

  @spec resume_reason(FSMData.t()) ::
          {:wait_children, StepExecution.t()}
          | :children_pending
          | :completed_cursor
          | :human_input_waiting
          | :fresh
  defp resume_reason(data) do
    case WorkflowGraph.get_current_step(data) do
      {:ok, %{step_type: :wait_children}} ->
        WaitChildren.resume_reason(data)

      _ ->
        case data.current_execution do
          %StepExecution{status: "completed", advanced_at: nil} -> :completed_cursor
          %StepExecution{status: "waiting", step_type: :human_input} -> :human_input_waiting
          _ -> :fresh
        end
    end
  end

  @spec execution_slot_options(FSMData.t()) :: keyword()
  defp execution_slot_options(%{concurrency_scope: %{id: id, max_concurrency: limit}})
       when is_integer(limit) and limit > 0 do
    [task_group_id: id, root_task_run_id: id, max_concurrency: limit]
  end

  defp execution_slot_options(%{concurrency_scope: %{id: id}}), do: [task_group_id: id]

  defp next_attempt_id(%{current_execution_id: execution_id}) when is_binary(execution_id) do
    case Repo.get(StepExecution, execution_id) do
      %StepExecution{status: status} when status in ["queued", "started", "in_progress"] ->
        execution_id

      _ ->
        Ecto.UUID.generate()
    end
  end

  defp next_attempt_id(_data), do: Ecto.UUID.generate()

  defp release_task_group(%{task_run_id: task_run_id, concurrency_scope: %{id: task_run_id}}),
    do: ExecutionPool.release_task_group(task_run_id)

  defp release_task_group(_data), do: :ok
end
