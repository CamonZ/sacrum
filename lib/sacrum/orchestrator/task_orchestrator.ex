defmodule Sacrum.Orchestrator.TaskOrchestrator do
  @moduledoc """
  Gen_statem for driving a task through its entire workflow lifecycle.

  States:
  - :initializing - Load workflow graph from DB, build steps/transitions maps
  - :awaiting_execution - Request pool slot, wait for grant
  - :executing - Create StepExecution, subscribe to PubSub, wait for daemon completion
  - :transitioning - Select next step, advance task, release pool slot
  - :completing - Mark task complete
  - :completed - Notify scheduler, stop
  - :failed - Release pool slot, stop

  Uses handle_event_function with state_enter enabled. Enter callbacks schedule
  :state_timeout so timeout handlers do the real work and can transition states.
  Registered via TaskRegistry: {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, task_id}}
  """

  @behaviour :gen_statem

  require Logger

  import Ecto.Query

  alias Sacrum.Orchestrator.{
    EntrySession,
    ExecutionDispatcher,
    ExecutionPool,
    FSMData,
    OutputArtifact,
    PromptRenderer,
    Retry,
    Scheduler,
    SessionBinding,
    TaskCompletion,
    TaskRunPlacement,
    WorkflowGraph
  }

  alias Sacrum.Orchestrator.ExecutionEvents
  alias Sacrum.Orchestrator.Routing.{HumanInput, RouteRecovery, RouteStep, WaitChildren}
  alias Sacrum.Orchestrator.TaskRuns.{Failure, Lookup, Root}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun, WorkflowStep}
  alias Sacrum.Repo.TaskHierarchy
  alias Sacrum.Repo.TaskWorkflows
  alias Sacrum.Routing.RouteMode

  require Sacrum.Repo.Schemas.StepExecution, as: Execution

  @typep fsm_transition ::
           :keep_state_and_data
           | {:keep_state, FSMData.t()}
           | {:keep_state, FSMData.t(), list()}
           | {:next_state, atom(), FSMData.t()}
           | {:stop, atom(), FSMData.t()}

  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) do
    task_id = Keyword.fetch!(opts, :task_id)
    user_id = Keyword.fetch!(opts, :user_id)
    task_run_id = Keyword.get(opts, :task_run_id)

    :gen_statem.start_link(
      {:via, Registry, {Sacrum.Orchestrator.TaskRegistry, task_id}},
      __MODULE__,
      {user_id, task_id, task_run_id},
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
  def init({user_id, task_id, task_run_id}) do
    case Repo.get(Task, task_id) do
      nil ->
        Logger.error("[TaskOrchestrator:#{task_id}] Task not found")
        :stop

      task ->
        with {:ok, task_run_id} <- ensure_task_run_id(task, task_run_id),
             {:ok, task_run} <- Lookup.fetch(task_run_id),
             {:ok, placed_task, placement_options} <-
               TaskRunPlacement.resolve_admission_options(task, task_run) do
          daemon_id = Keyword.fetch!(placement_options, :daemon_id)
          daemon_max_concurrency = Keyword.fetch!(placement_options, :daemon_max_concurrency)
          concurrency_scope = concurrency_scope(placement_options)
          current_execution = current_execution(task_run, placed_task.current_step_id)

          data = %FSMData{
            user_id: user_id,
            task: placed_task,
            task_run: task_run,
            task_run_id: task_run_id,
            concurrency_scope: concurrency_scope,
            daemon_id: daemon_id,
            daemon_max_concurrency: daemon_max_concurrency,
            project_id: placed_task.project_id,
            current_execution: current_execution,
            current_execution_id: current_execution && current_execution.id
          }

          Logger.info(
            "[TaskOrchestrator:#{task_id}] Starting user=#{user_id} project=#{placed_task.project_id} task_run=#{task_run_id} workflow=#{inspect(placed_task.workflow_id)} step=#{inspect(placed_task.current_step_id)}"
          )

          {:ok, :initializing, data}
        else
          {:error, reason} ->
            Logger.error(
              "[TaskOrchestrator:#{task_id}] Failed to initialize TaskRun: #{inspect(reason)}"
            )

            :stop
        end
    end
  end

  @impl :gen_statem
  # Catches every exit path — normal stops, crashes, and shutdowns — so a
  # supervisor-killed or exception-terminated process still leaves a trace.
  # Without this, 6304d1b9-style "process gone, no observable error" incidents
  # are impossible to diagnose from logs alone.
  def terminate(reason, state, %{task: task} = data) do
    task_id = task.id

    msg =
      "[TaskOrchestrator:#{task_id}] terminate reason=#{inspect(reason)} state=#{inspect(state)} " <>
        "current_step=#{inspect(task.current_step_id)} slot_id=#{inspect(data.slot_id)}"

    case reason do
      :normal ->
        Logger.info(msg)

      :shutdown ->
        Logger.warning(msg)

      {:shutdown, _} ->
        Logger.warning(msg)

      _ ->
        Logger.error(msg <> " current_execution=#{inspect(data.current_execution_id)}")

        release_task_group(data)
    end

    if data.slot_id, do: ExecutionPool.release_slot(data.slot_id)

    :ok
  end

  def terminate(reason, state, _data) do
    Logger.error(
      "[TaskOrchestrator] terminate without data reason=#{inspect(reason)} state=#{inspect(state)}"
    )

    :ok
  end

  # ===== ENTER CALLBACKS =====
  # States needing work schedule a 0ms :state_timeout so work happens in the
  # timeout handler (allowing further transitions). :executing does setup in
  # enter and waits for external PubSub events.

  @impl :gen_statem
  def handle_event(:enter, prev_state, state, data)
      when state in [:initializing, :awaiting_execution, :transitioning, :completing] do
    Logger.info("[TaskOrchestrator:#{data.task.id}] enter #{prev_state} -> #{state}")
    {:keep_state_and_data, [{:state_timeout, 0, :run}]}
  end

  def handle_event(:enter, prev_state, :executing, data) do
    task_id = data.task.id

    Logger.info(
      "[TaskOrchestrator:#{task_id}] enter #{prev_state} -> :executing, step=#{data.task.current_step_id}"
    )

    with {:ok, task} <- reload_task(data.task.id),
         {:ok, current_step} <- WorkflowGraph.get_current_step(data) do
      data = %{data | task: task}

      case current_step.step_type do
        :finish -> complete_finish_step(data)
        :wait_children -> {:keep_state_and_data, [{:state_timeout, 0, :wait_children}]}
        :human_input -> handle_human_input_entry(data, task, current_step)
        _ -> dispatch_execution(data, task, current_step)
      end
    else
      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Failed to dispatch execution: #{inspect(reason)}"
        )

        {:keep_state, data, [{:state_timeout, 0, :fail}]}
    end
  end

  def handle_event(:enter, prev_state, :completed, data) do
    task_id = data.task.id
    Logger.info("[TaskOrchestrator:#{task_id}] enter #{prev_state} -> :completed, stopping")
    release_task_group(data)
    Scheduler.notify_task_completed(task_id, %{status: "completed"})
    {:stop, :normal, data}
  end

  def handle_event(:enter, prev_state, :failed, data) do
    Logger.error("[TaskOrchestrator:#{data.task.id}] enter #{prev_state} -> :failed, stopping")
    if data.slot_id, do: ExecutionPool.release_slot(data.slot_id)
    release_task_group(data)
    mark_run_failed_if_active(data, :orchestrator_failed, %{previous_state: prev_state})
    {:stop, :normal, data}
  end

  # ===== STATE TIMEOUT HANDLERS =====
  # These do the actual work and can transition states.

  # :fail timeout — used by :executing enter callbacks when setup fails
  def handle_event(:state_timeout, :fail, :executing, data) do
    {:next_state, :failed, data}
  end

  def handle_event(:state_timeout, :wait_children, :executing, data) do
    case WaitChildren.handle_wait_children_entry(data) do
      {:stop_parent, new_data} -> {:stop, :normal, new_data}
      {:advance_parent, new_data} -> {:next_state, :transitioning, new_data}
      {:error_parent, new_data} -> {:next_state, :failed, new_data}
    end
  end

  def handle_event(:state_timeout, :run, :initializing, data) do
    task_id = data.task.id

    case WorkflowGraph.load_validated_workflow_and_graph(data.user_id, data.task) do
      {:ok, workflow, steps, transitions, transition_sessions} ->
        Logger.info(
          "[TaskOrchestrator:#{task_id}] Loaded workflow #{workflow.id} with #{map_size(steps)} steps"
        )

        data =
          EntrySession.seed(%{
            data
            | workflow: workflow,
              steps: steps,
              transitions: transitions,
              transition_sessions: transition_sessions
          })

        case data.current_execution do
          %StepExecution{id: id, status: status}
          when status in ["failed", "cancelled", "stopped", "invalidated"] ->
            handle_execution_status_changed(id, status, data)

          _ ->
            {:next_state, :awaiting_execution, data}
        end

      {:error, reason} ->
        Logger.error("[TaskOrchestrator:#{task_id}] Failed to enter workflow: #{inspect(reason)}")
        {:next_state, :failed, data}
    end
  end

  def handle_event(:state_timeout, :run, :awaiting_execution, data) do
    handle_awaiting_execution(data)
  end

  def handle_event(:state_timeout, :run, :transitioning, data) do
    task_id = data.task.id

    case WorkflowGraph.get_current_step(data) do
      {:ok, current_step} ->
        transition_current_step(data, current_step)

      {:error, reason} ->
        Logger.error("[TaskOrchestrator:#{task_id}] Error in :transitioning: #{inspect(reason)}")
        ExecutionPool.release_slot(data.slot_id)
        {:next_state, :failed, %{data | slot_id: nil}}
    end
  end

  def handle_event(:state_timeout, :run, :completing, data) do
    task_id = data.task.id

    case TaskCompletion.handle_completion(data) do
      {:ok, :completed, new_data} ->
        {:next_state, :completed, new_data}

      {:error, reason} ->
        Logger.error("[TaskOrchestrator:#{task_id}] Completion failed: #{inspect(reason)}")
        {:next_state, :failed, data}
    end
  end

  # ===== INFO HANDLERS (PubSub) =====

  def handle_event(
        :info,
        %Phoenix.Socket.Broadcast{
          event: "step_execution_status_changed",
          payload: %{id: execution_id, status: status}
        },
        :executing,
        data
      ) do
    handle_execution_status_changed(execution_id, status, data)
  end

  def handle_event(
        :info,
        {:step_execution_status_changed, %{id: execution_id, status: status}},
        :executing,
        data
      ) do
    handle_execution_status_changed(execution_id, status, data)
  end

  def handle_event(:info, _message, :executing, _data), do: :keep_state_and_data

  # Catch-all for unhandled events in any state
  def handle_event(event_type, event_content, state, data) do
    Logger.warning(
      "[TaskOrchestrator:#{data.task.id}] Unhandled event type=#{inspect(event_type)} content=#{inspect(event_content)} state=#{inspect(state)}"
    )

    :keep_state_and_data
  end

  # ===== TRANSITION HANDLERS =====

  @spec transition_current_step(FSMData.t(), struct()) :: fsm_transition()
  defp transition_current_step(data, %{step_type: :route}) do
    Logger.error(
      "[TaskOrchestrator:#{data.task.id}] Route steps are local and cannot complete a daemon execution"
    )

    ExecutionPool.release_slot(data.slot_id)
    {:next_state, :failed, %{data | slot_id: nil}}
  end

  defp transition_current_step(data, %{step_type: type} = current_step)
       when type in [:llm_inference, :structured_inference, :execute, :human_input] do
    handle_single_transition_step(data, current_step)
  end

  defp transition_current_step(data, %{step_type: :wait_children} = current_step) do
    handle_wait_children_transition(data, current_step)
  end

  defp transition_current_step(data, %{step_type: other}) do
    Logger.error("[TaskOrchestrator:#{data.task.id}] Unknown step type: #{other}")
    ExecutionPool.release_slot(data.slot_id)
    {:next_state, :failed, %{data | slot_id: nil}}
  end

  @spec handle_wait_children_transition(FSMData.t(), struct()) :: fsm_transition()
  defp handle_wait_children_transition(data, current_step) do
    task_id = data.task.id
    next_transitions = WorkflowGraph.get_outgoing_transitions(data, current_step.id)

    with {:ok, next_step_id} <- WorkflowGraph.select_single_transition(next_transitions),
         {:ok, %{task: updated_task}} <-
           commit_wait_children_transition(data, current_step, next_step_id) do
      ExecutionPool.release_slot(data.slot_id)

      continue_after_step_transition(next_step_id, %{
        data
        | task: updated_task,
          slot_id: nil,
          pending_session: WorkflowGraph.transition_session(data, current_step.id, next_step_id)
      })
    else
      {:error, :no_outgoing_transitions} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Malformed wait_children step has no outgoing transitions"
        )

        ExecutionPool.release_slot(data.slot_id)
        {:next_state, :failed, %{data | slot_id: nil}}

      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Error in wait_children transition: #{inspect(reason)}"
        )

        ExecutionPool.release_slot(data.slot_id)
        {:next_state, :failed, %{data | slot_id: nil}}
    end
  end

  @spec handle_human_input_entry(FSMData.t(), Task.t(), struct()) :: fsm_transition()
  defp handle_human_input_entry(data, task, current_step) do
    case HumanInput.handle_entry(data, task, current_step) do
      {:parked, new_data} -> {:stop, :normal, new_data}
      {:error, new_data} -> {:next_state, :failed, new_data}
    end
  end

  @spec handle_single_transition_step(FSMData.t(), struct()) :: fsm_transition()
  defp handle_single_transition_step(data, current_step) do
    task_id = data.task.id
    next_transitions = WorkflowGraph.get_outgoing_transitions(data, current_step.id)

    with {:ok, next_step_id} <- WorkflowGraph.select_single_transition(next_transitions),
         {:ok, %{task: updated_task}} <-
           commit_task_step_transition(data, current_step, next_step_id) do
      ExecutionPool.release_slot(data.slot_id)

      continue_after_step_transition(next_step_id, %{
        data
        | task: updated_task,
          slot_id: nil,
          pending_session: WorkflowGraph.transition_session(data, current_step.id, next_step_id)
      })
    else
      {:error, :stale_cursor} ->
        {:stop, :normal, data}

      {:error, :no_outgoing_transitions} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Malformed non-finish step has no outgoing transitions"
        )

        ExecutionPool.release_slot(data.slot_id)
        {:next_state, :failed, %{data | slot_id: nil}}

      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Error in single transition: #{inspect(reason)}"
        )

        ExecutionPool.release_slot(data.slot_id)
        {:next_state, :failed, %{data | slot_id: nil}}
    end
  end

  @spec commit_wait_children_transition(FSMData.t(), struct(), binary()) ::
          {:ok, map()} | {:error, term()}
  defp commit_wait_children_transition(data, current_step, next_step_id) do
    decision = TaskCompletion.next_state_decision(next_step_id, data)

    Repo.transaction(fn ->
      with :ok <- WorkflowGraph.validate_stop_destination(data, next_step_id),
           {:ok, changes} <- maybe_complete_waiting_execution(data, %{}),
           :ok <- persist_wait_children_output(data, current_step, changes),
           {:ok, changes} <- advance_task_step(data, next_step_id, changes),
           {:ok, changes} <-
             TaskCompletion.maybe_mark_task_run_completed_for_decision(data, decision, changes) do
        changes
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # The waiting execution may belong to an earlier run of this task (retry after
  # a failed wake), so persist from the row completed in this transaction
  # rather than re-fetching it scoped to the current run.
  defp persist_wait_children_output(data, step, %{waiting_execution: %StepExecution{} = execution}) do
    OutputArtifact.persist(data, step, execution)
  end

  defp persist_wait_children_output(data, step, _changes) do
    OutputArtifact.persist(data, step)
  end

  @spec commit_task_step_transition(FSMData.t(), WorkflowStep.t(), binary()) ::
          {:ok, map()} | {:error, term()}
  defp commit_task_step_transition(data, current_step, next_step_id) do
    decision = TaskCompletion.next_state_decision(next_step_id, data)

    Repo.transaction(fn ->
      with :ok <- claim_completed_cursor(data),
           :ok <- WorkflowGraph.validate_stop_destination(data, next_step_id),
           :ok <- OutputArtifact.persist(data, current_step),
           {:ok, changes} <- advance_task_step(data, next_step_id, %{}),
           {:ok, changes} <-
             TaskCompletion.maybe_mark_task_run_completed_for_decision(data, decision, changes) do
        changes
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # Consume this exact completion in the transaction that advances the task.
  # The marker distinguishes subsequent visits even on a self-transition.
  defp claim_completed_cursor(data) do
    run = Repo.one!(from r in TaskRun, where: r.id == ^data.task_run_id, lock: "FOR UPDATE")

    if run.status in [:queued, :executing] and
         run.latest_step_execution_id == data.current_execution_id do
      query =
        from e in StepExecution,
          where:
            e.id == ^data.current_execution_id and e.task_run_id == ^run.id and
              e.step_id == ^data.task.current_step_id and e.status == "completed" and
              is_nil(e.advanced_at)

      case Repo.update_all(query, set: [advanced_at: DateTime.utc_now()]) do
        {1, _} -> :ok
        {0, _} -> {:error, :stale_cursor}
      end
    else
      {:error, :stale_cursor}
    end
  end

  @spec continue_after_step_transition(binary(), FSMData.t()) :: fsm_transition()
  defp continue_after_step_transition(next_step_id, data) do
    data = %{data | current_execution: nil, current_execution_id: nil}

    case TaskCompletion.next_state_decision(next_step_id, data) do
      {:stop, :normal,
       %{outcome_kind: "completed", outcome_context: %{"reason" => "finish_step"}}} ->
        :ok = Scheduler.notify_task_completed(data.task.id, %{status: "completed"})
        {:stop, :normal, data}

      _decision ->
        TaskCompletion.determine_next_state(next_step_id, data)
    end
  end

  @spec bypass_stop_step(FSMData.t()) :: fsm_transition()
  defp bypass_stop_step(data) do
    task_id = data.task.id
    stop_step_id = data.task.current_step_id
    next_transitions = WorkflowGraph.get_outgoing_transitions(data, stop_step_id)

    with {:ok, next_step_id} <- WorkflowGraph.select_single_transition(next_transitions),
         entry_session = EntrySession.stop_bypass(data, stop_step_id, next_step_id),
         {:ok, %{task: updated_task}} <- commit_stop_bypass(data, next_step_id, entry_session) do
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

  # The entry directive is stored with the task advance so a restart before
  # the destination dispatches still enters the boundary run's conversation.
  @spec commit_stop_bypass(FSMData.t(), binary(), map() | nil) :: {:ok, map()} | {:error, term()}
  defp commit_stop_bypass(data, next_step_id, entry_session) do
    Repo.transaction(fn ->
      with :ok <- WorkflowGraph.validate_stop_destination(data, next_step_id),
           {:ok, changes} <- advance_task_step(data, next_step_id, %{}),
           {:ok, changes} <- put_entry_session(data, entry_session, changes) do
        changes
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @spec maybe_complete_waiting_execution(FSMData.t(), map()) :: {:ok, map()} | {:error, term()}
  defp maybe_complete_waiting_execution(data, changes) do
    case latest_waiting_execution(data.task.id) do
      nil ->
        {:ok, changes}

      execution ->
        children = TaskHierarchy.get_children(data.task)
        output = WaitChildren.snapshot_output(data.task, children)

        execution
        |> StepExecution.update_changeset(%{status: "completed", output: output})
        |> Repo.update()
        |> put_transaction_change(changes, :waiting_execution)
    end
  end

  @spec advance_task_step(FSMData.t(), binary(), map()) :: {:ok, map()} | {:error, term()}
  defp advance_task_step(data, next_step_id, changes) do
    with {:ok, changeset} <-
           TaskWorkflows.advance_to_step_changeset(data.task, next_step_id,
             skip_orchestrator_check: true
           ),
         {:ok, task} <- Repo.update(changeset) do
      {:ok, Map.put(changes, :task, task)}
    end
  end

  @spec put_entry_session(FSMData.t(), map() | nil, map()) :: {:ok, map()} | {:error, term()}
  defp put_entry_session(_data, nil, changes), do: {:ok, changes}

  defp put_entry_session(data, entry_session, changes) do
    with {:ok, task_run} <- Lookup.fetch(data.task_run_id) do
      task_run
      |> TaskRun.entry_session_changeset(entry_session)
      |> Repo.update()
      |> put_transaction_change(changes, :task_run)
    end
  end

  @spec put_transaction_change({:ok, term()} | {:error, term()}, map(), atom()) ::
          {:ok, map()} | {:error, term()}
  defp put_transaction_change({:ok, value}, changes, key), do: {:ok, Map.put(changes, key, value)}
  defp put_transaction_change({:error, reason}, _changes, _key), do: {:error, reason}

  # ===== PRIVATE HELPERS =====

  @spec ensure_task_run_id(Task.t(), binary() | nil) :: {:ok, binary()} | {:error, term()}
  defp ensure_task_run_id(_task, task_run_id) when is_binary(task_run_id), do: {:ok, task_run_id}

  defp ensure_task_run_id(task, nil) do
    with {:ok, task_run} <- Root.get_or_create(task) do
      {:ok, task_run.id}
    end
  end

  @spec mark_run_failed_if_active(map(), term(), map()) :: :ok
  defp mark_run_failed_if_active(%{task_run_id: nil}, _reason, _context), do: :ok

  defp mark_run_failed_if_active(%{task_run_id: task_run_id} = data, reason, context) do
    context =
      Map.merge(
        %{
          task_id: data.task.id,
          current_execution_id: data.current_execution_id,
          run_retry_attempt: data.run_retry_attempt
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

  @spec complete_finish_step(FSMData.t()) :: fsm_transition()
  defp complete_finish_step(data) do
    ExecutionPool.release_slot(data.slot_id)

    data = %{data | slot_id: nil}

    case TaskCompletion.handle_completion(data) do
      {:ok, :completed, new_data} ->
        {:next_state, :completed, new_data}

      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{data.task.id}] Finish completion failed: #{inspect(reason)}"
        )

        {:next_state, :failed, data}
    end
  end

  @spec handle_execution_status_changed(binary(), String.t(), FSMData.t()) :: fsm_transition()
  defp handle_execution_status_changed(execution_id, _status, %{current_execution_id: current})
       when execution_id != current,
       do: :keep_state_and_data

  defp handle_execution_status_changed(execution_id, "completed", data) do
    data = update_current_execution(data, "completed")
    {:ok, step} = WorkflowGraph.get_current_step(data)

    Logger.info(
      "[TaskOrchestrator:#{data.task.id}] Execution #{execution_id} completed step_type=#{step.step_type}"
    )

    {:next_state, :transitioning, %{data | run_retry_attempt: 0}}
  end

  defp handle_execution_status_changed(execution_id, "failed", data) do
    data
    |> update_current_execution("failed")
    |> then(&Retry.handle_execution_failure(execution_id, &1))
  end

  defp handle_execution_status_changed(_execution_id, status, data)
       when status in ["cancelled", "stopped", "invalidated"] do
    ExecutionPool.release_slot(data.slot_id)
    {:next_state, :failed, data |> update_current_execution(status) |> Map.put(:slot_id, nil)}
  end

  defp handle_execution_status_changed(_execution_id, status, data) do
    {:keep_state, update_current_execution(data, status)}
  end

  defp update_current_execution(
         %{current_execution: %StepExecution{} = execution} = data,
         status
       ) do
    %{data | current_execution: %{execution | status: status}}
  end

  defp update_current_execution(data, _status), do: data

  @spec reload_task(binary()) :: {:ok, Task.t()} | {:error, :task_not_found}
  defp reload_task(task_id) do
    case Repo.get(Task, task_id) do
      nil -> {:error, :task_not_found}
      task -> {:ok, PromptRenderer.preload_for_rendering(task)}
    end
  end

  @spec dispatch_execution(FSMData.t(), Task.t(), struct()) :: fsm_transition()
  defp dispatch_execution(data, task, current_step) do
    task_id = data.task.id

    case ExecutionDispatcher.create_and_dispatch(
           task,
           current_step,
           data.task_run,
           data.pending_handoff,
           reuse_active: true,
           session: data.pending_session
         ) do
      {:ok, execution} ->
        :ok = ExecutionEvents.subscribe(execution.id)
        # A daemon can commit its result before the subscription is installed.
        execution = Repo.get!(StepExecution, execution.id)

        if Execution.terminal_status(execution.status) do
          send(
            self(),
            {:step_execution_status_changed, %{id: execution.id, status: execution.status}}
          )
        end

        Logger.info(
          "[TaskOrchestrator:#{task_id}] Dispatched execution #{execution.id} step=#{current_step.name}"
        )

        {:keep_state,
         %{
           data
           | current_execution: execution,
             task_run: %{data.task_run | latest_step_execution_id: execution.id},
             current_execution_id: execution.id,
             pending_handoff: nil,
             pending_session: nil
         }}

      {:error, :stale_dispatch} ->
        {:stop, :normal, data}

      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Failed to dispatch execution: #{inspect(reason)}"
        )

        ExecutionPool.release_slot(data.slot_id)
        {:keep_state, %{data | slot_id: nil}, [{:state_timeout, 0, :fail}]}
    end
  end

  @spec request_execution_slot(binary(), FSMData.t()) ::
          {:next_state, :executing | :failed, FSMData.t()}
  defp request_execution_slot(task_id, data) do
    attempt_id = next_attempt_id(data)

    opts =
      execution_slot_options(data) ++
        [
          daemon_id: data.daemon_id,
          daemon_max_concurrency: data.daemon_max_concurrency,
          attempt_id: attempt_id,
          execution_id: data.current_execution_id
        ]

    case ExecutionPool.request_slot(self(), :infinity, opts) do
      {:ok, slot_id} ->
        Logger.info(
          "[TaskOrchestrator:#{task_id}] Got admission slot #{slot_id} daemon=#{inspect(data.daemon_id)} scope=#{inspect(data.concurrency_scope)}"
        )

        {:next_state, :executing, %{data | slot_id: slot_id}}

      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Failed to request pool slot: #{inspect(reason)}"
        )

        {:next_state, :failed, data}
    end
  end

  @spec enter_route_step(FSMData.t(), struct()) :: fsm_transition()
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

  @spec handle_awaiting_execution(FSMData.t()) :: fsm_transition()
  defp handle_awaiting_execution(data) do
    task_id = data.task.id

    case WorkflowGraph.get_current_step(data) do
      {:ok, %{step_type: type} = step}
      when type != :llm_inference and
             data.pending_session != nil ->
        reject_pending_session(data, step)

      {:ok, %{step_type: :finish}} ->
        complete_finish_step(data)

      {:ok, %{step_type: :stop}} ->
        bypass_stop_step(data)

      {:ok, %{step_type: :route} = route_step} ->
        enter_route_step(data, route_step)

      _ ->
        continue_awaiting_execution(task_id, data)
    end
  end

  # A resume or fork that reaches a step outside llm_inference (a child's
  # entry step, or an inter_workflow destination) fails the run rather than
  # silently dropping the conversation. A new-conversation directive is moot.
  @spec reject_pending_session(FSMData.t(), WorkflowStep.t()) :: fsm_transition()
  defp reject_pending_session(data, step) do
    if SessionBinding.continues?(data.pending_session) do
      reason = {:session_requires_llm_inference, step.id}

      Logger.error(
        "[TaskOrchestrator:#{data.task.id}] Cannot enter step=#{step.id}: #{inspect(reason)}"
      )

      mark_run_failed_if_active(data, {:dispatch_failed, reason}, %{})
      {:next_state, :failed, data}
    else
      handle_awaiting_execution(%{data | pending_session: nil})
    end
  end

  @spec continue_awaiting_execution(binary(), FSMData.t()) :: fsm_transition()
  defp continue_awaiting_execution(task_id, data) do
    case RouteRecovery.restore(data) do
      {:ok, recovered} ->
        resume_awaiting_execution(task_id, recovered)

      {:error, :route_recovery_inconsistent} ->
        Logger.error(
          "[TaskOrchestrator:#{task_id}] Failed deterministic route recovery: :route_recovery_inconsistent"
        )

        {:next_state, :failed, data}
    end
  end

  @spec resume_awaiting_execution(binary(), FSMData.t()) :: fsm_transition()
  defp resume_awaiting_execution(task_id, data) do
    case resume_reason(data) do
      :wait_children ->
        Logger.info(
          "[TaskOrchestrator:#{task_id}] Resuming from wait_children, transitioning directly"
        )

        {:next_state, :transitioning, data}

      :completed_cursor ->
        Logger.info("[TaskOrchestrator:#{task_id}] Advancing the completed cursor")

        {:next_state, :transitioning, data}

      :human_input_waiting ->
        Logger.info("[TaskOrchestrator:#{task_id}] human_input is still waiting, stopping")
        {:stop, :normal, data}

      :fresh ->
        case WorkflowGraph.get_current_step(data) do
          {:ok, %{step_type: type}} when type in [:human_input, :wait_children] ->
            {:next_state, :executing, data}

          _ ->
            request_execution_slot(task_id, data)
        end
    end
  end

  @spec resume_reason(FSMData.t()) ::
          :wait_children | :completed_cursor | :human_input_waiting | :fresh
  defp resume_reason(data) do
    case WorkflowGraph.get_current_step(data) do
      {:ok, %{step_type: :wait_children}} ->
        if latest_waiting_execution(data.task.id), do: :wait_children, else: :fresh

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

  defp concurrency_scope(options) do
    case Keyword.get(options, :task_group_id) do
      id when is_binary(id) ->
        %{id: id, max_concurrency: Keyword.get(options, :max_concurrency)}

      _ ->
        nil
    end
  end

  defp next_attempt_id(%{current_execution_id: execution_id}) when is_binary(execution_id) do
    case Repo.get(StepExecution, execution_id) do
      %StepExecution{status: status} when status in ["queued", "started", "in_progress"] ->
        execution_id

      _ ->
        Ecto.UUID.generate()
    end
  end

  defp next_attempt_id(_data), do: Ecto.UUID.generate()

  defp current_execution(%TaskRun{id: run_id, latest_step_execution_id: execution_id}, step_id)
       when is_binary(execution_id) and is_binary(step_id) do
    Repo.get_by(StepExecution, id: execution_id, task_run_id: run_id, step_id: step_id)
  end

  defp current_execution(_task_run, _step_id), do: nil

  @spec latest_waiting_execution(binary()) :: StepExecution.t() | nil
  defp latest_waiting_execution(task_id) do
    Repo.one(
      from(e in StepExecution,
        where: e.task_id == ^task_id and e.status == "waiting",
        order_by: [desc: e.inserted_at],
        limit: 1
      )
    )
  end

  defp release_task_group(%{task_run_id: task_run_id, concurrency_scope: %{id: task_run_id}}),
    do: ExecutionPool.release_task_group(task_run_id)

  defp release_task_group(_data), do: :ok
end
