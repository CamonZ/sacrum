defmodule Sacrum.Orchestrator.Routing.RouteStep do
  @moduledoc """
  Route-step orchestration for local deterministic evaluation.

  Routes are entered from `:awaiting_execution` before any execution-pool
  allocation and persist their audit and transition atomically.
  """

  require Logger

  alias Ecto.Multi

  alias Sacrum.Orchestrator.{
    ExecutionPool,
    FSMData,
    OutputValidator,
    Scheduler,
    TaskCompletion,
    WorkflowGraph
  }

  alias Sacrum.Orchestrator.Routing.{InterWorkflow, RouteAudit, RouteProvenance}
  alias Sacrum.Orchestrator.TaskRuns.StateTransitions
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun, WorkflowStep}
  alias Sacrum.Repo.TaskWorkflows
  alias Sacrum.Routing.{RouteContext, RouteEvaluator}
  alias Sacrum.TaskRuns.Status

  @spec handle_deterministic_route_step(FSMData.t(), WorkflowStep.t(), map()) ::
          {:next_state, atom(), FSMData.t()} | {:stop, atom(), FSMData.t()}
  def handle_deterministic_route_step(data, current_step, program) do
    with {:ok, provenance} <- RouteProvenance.resolve(data, current_step),
         {:ok, _run} <- Status.validate_dispatchable(provenance.task_run),
         {:ok, input} <- validated_predecessor_input(provenance),
         {:ok, context} <- build_route_context(data.task, current_step.id, input),
         {:ok, result} <- RouteEvaluator.evaluate(program, context),
         {:ok, {graph, target}} <- load_destination(data, result.transition),
         {:ok, plan} <-
           plan(data, %{
             graph: graph,
             target: target,
             result: result,
             program: program,
             context: context,
             provenance: provenance,
             execution_id: Ecto.UUID.generate(),
             now: DateTime.utc_now()
           }),
         {:ok, committed} <- commit(data, provenance, context.execution.step_visit_count, plan) do
      Logger.info(
        "[TaskOrchestrator:#{data.task.id}] route decision execution=#{committed.route_execution.id} destination=#{committed.task.current_step_id}"
      )

      ExecutionPool.release_slot(data.slot_id)

      next_data = %{
        WorkflowGraph.install(data, plan.dest_graph)
        | task: committed.task,
          task_run: committed.task_run,
          slot_id: nil,
          pending_handoff: result.handoff,
          pending_session: RouteAudit.session(result)
      }

      Enum.each(plan.effects, &perform_effect/1)
      TaskCompletion.to_fsm_transition(plan.decision, next_data)
    else
      {:error, reason} ->
        Logger.error(
          "[TaskOrchestrator:#{data.task.id}] Error in deterministic route transition: #{inspect(reason)}"
        )

        ExecutionPool.release_slot(data.slot_id)
        {:next_state, :failed, %{data | slot_id: nil}}
    end
  end

  defp validated_predecessor_input(%{source_execution: execution, source_step: source_step}) do
    if is_binary(execution.output) do
      case OutputValidator.decode_and_validate(
             execution.output,
             WorkflowStep.output_schema(source_step)
           ) do
        {:error, %Jason.DecodeError{}} -> {:error, :invalid_json}
        other -> other
      end
    else
      {:error, :route_predecessor_output_missing}
    end
  end

  defp build_route_context(task, route_step_id, previous_output) do
    task_input = %{"level" => task.level, "tags" => task.tags || []}
    visit_count = RouteAudit.visit_count(task, route_step_id)
    RouteContext.build(previous_output, task_input, visit_count)
  end

  defp load_destination(data, %{type: :intra_workflow, step_id: id}) do
    {:ok, {WorkflowGraph.from_fsm_data(data), id}}
  end

  defp load_destination(data, %{type: :inter_workflow, workflow_id: id}) do
    with {:ok, workflow} <- InterWorkflow.validate_destination_workflow(data, id),
         {:ok, edge} <- InterWorkflow.fetch_workflow_transition(data.task.workflow_id, id),
         {:ok, graph} <- WorkflowGraph.load(workflow) do
      {:ok, {graph, edge.target_step_id}}
    end
  end

  @doc "Plans the audit, run cursor, task position, and post-commit effects from a loaded route."
  @spec plan(FSMData.t(), %{
          graph: WorkflowGraph.t(),
          target: binary() | nil,
          result: RouteEvaluator.result(),
          program: Sacrum.Routing.RouteConfig.t(),
          context: RouteContext.t(),
          provenance: RouteProvenance.provenance(),
          now: DateTime.t(),
          execution_id: binary()
        }) :: {:ok, map()} | {:error, term()}
  def plan(data, input) do
    transition = input.result.transition

    with {:ok, step} <- target_step(data, input.graph, transition.type, input.target),
         decision when elem(decision, 0) != :failed <-
           TaskCompletion.next_state_decision(step.id, input.graph),
         :ok <- WorkflowGraph.validate_stop_destination(input.graph, step.id) do
      {:ok,
       %{
         dest_graph: input.graph,
         decision: decision,
         effects: effects(decision, data.task.id),
         route_execution: audit_changeset(data, input),
         task: TaskWorkflows.position_changeset(data.task, step, input.now),
         execution_id: input.execution_id,
         now: input.now
       }}
    else
      {:failed, reason} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp target_step(data, graph, :intra_workflow, id) do
    with {:ok, step} <- WorkflowGraph.fetch_step(graph, id) do
      if WorkflowGraph.transition_exists?(graph, data.task.current_step_id, id),
        do: {:ok, step},
        else: {:error, :no_step_transition}
    end
  end

  defp target_step(_data, graph, :inter_workflow, id),
    do: InterWorkflow.resolve_target_step(graph.workflow, id)

  defp audit_changeset(data, input) do
    step = input.provenance.route_step
    result = input.result
    transition = result.transition

    %StepExecution{id: input.execution_id, user_id: data.user_id, project_id: data.project_id}
    |> StepExecution.create_changeset(%{
      task_id: data.task.id,
      task_run_id: input.provenance.task_run.id,
      workflow_id: data.task.workflow_id,
      step_id: step.id,
      step_name: step.name,
      step_type: :route,
      status: "completed",
      context: RouteAudit.context(input.provenance, input.program, input.context, result),
      transition_result: RouteAudit.transition_result(transition),
      handoff: result.handoff
    })
    |> StepExecution.put_config(step.config)
  end

  defp run_changeset(run, id, {:stop, :normal, %{outcome_kind: "run_boundary"} = attrs}, now),
    do:
      StateTransitions.run_boundary_changeset(
        run,
        Map.put(attrs, :latest_step_execution_id, id),
        now
      )

  defp run_changeset(run, id, {:stop, :normal, attrs}, now),
    do:
      StateTransitions.completed_changeset(
        run,
        Map.put(attrs, :latest_step_execution_id, id),
        now
      )

  defp run_changeset(run, id, {:next_state, _}, _now),
    do: TaskRun.update_changeset(run, %{latest_step_execution_id: id})

  defp effects({:stop, :normal, %{outcome_kind: "completed"}}, id),
    do: [{:notify_task_completed, id}]

  defp effects(_decision, _id), do: []

  defp perform_effect({:notify_task_completed, id}),
    do: :ok = Scheduler.notify_task_completed(id, %{status: "completed"})

  @dialyzer {:no_opaque, commit: 4}
  defp commit(data, provenance, visit, plan) do
    Multi.new()
    |> Multi.run(:cursor, fn _, _ -> verify_visit(data.task, provenance, visit) end)
    |> Multi.insert(:route_execution, plan.route_execution)
    |> Multi.update(:task_run, fn %{cursor: locked} ->
      run_changeset(locked, plan.execution_id, plan.decision, plan.now)
    end)
    |> Multi.update(:task, plan.task)
    |> Repo.transaction()
    |> case do
      {:ok, changes} -> {:ok, changes}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  defp verify_visit(task, provenance, visit) do
    with {:ok, locked} <- RouteProvenance.lock_cursor(provenance) do
      if RouteAudit.visit_count(task, provenance.route_step.id) == visit,
        do: {:ok, locked},
        else: {:error, :route_visit_changed}
    end
  end
end
