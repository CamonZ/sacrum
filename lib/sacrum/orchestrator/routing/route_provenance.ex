defmodule Sacrum.Orchestrator.Routing.RouteProvenance do
  @moduledoc """
  Resolves the completed execution that supplied a deterministic route input.

  A TaskRun cursor is the only runtime provenance source.  This deliberately
  does not select a task-global "latest completed" execution: unrelated runs,
  retries, and later work on another branch must not change a route decision.
  """

  import Ecto.Query

  alias Sacrum.Orchestrator.TaskRuns.Lookup
  alias Sacrum.Orchestrator.WorkflowGraph
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun, WorkflowStep}

  alias Sacrum.TaskRuns.Status

  @run_fields ~w(id task_id project_id user_id status latest_step_execution_id)a
  @source_fields ~w(id task_run_id task_id project_id user_id workflow_id step_id status output)a

  @type provenance :: %{
          task_run: Sacrum.Repo.Schemas.TaskRun.t(),
          source_execution: StepExecution.t(),
          source_step: WorkflowStep.t(),
          route_step: WorkflowStep.t()
        }

  @type error ::
          :route_provenance_missing_task_run
          | :task_run_not_found
          | :route_provenance_missing_cursor
          | :route_provenance_cursor_execution_not_found
          | :route_provenance_source_step_not_found
          | :route_provenance_source_not_in_workflow
          | :route_provenance_no_incoming_transition

  @doc """
  Loads the active TaskRun and its completed cursor execution.

  The cursor is scoped to the task and run, not the task's current workflow,
  so restart recovery can still see a route audit after an inter-workflow hop.
  """
  @spec fetch_completed_cursor(map()) ::
          {:ok, {Sacrum.Repo.Schemas.TaskRun.t(), StepExecution.t()}} | {:error, error()}
  def fetch_completed_cursor(%{task_run_id: nil}),
    do: {:error, :route_provenance_missing_task_run}

  def fetch_completed_cursor(data) do
    query = completed_cursor_query(data)

    case Repo.one(query) do
      nil -> {:error, :task_run_not_found}
      {%{latest_step_execution_id: nil}, nil} -> {:error, :route_provenance_missing_cursor}
      {_run, nil} -> {:error, :route_provenance_cursor_execution_not_found}
      {run, execution} -> {:ok, {run, execution}}
    end
  end

  defp completed_cursor_query(data) do
    from r in TaskRun,
      left_join: e in StepExecution,
      on:
        e.id == r.latest_step_execution_id and e.task_run_id == r.id and
          e.task_id == r.task_id and e.project_id == r.project_id and e.user_id == r.user_id and
          e.status == "completed",
      where:
        r.id == ^data.task_run_id and r.task_id == ^data.task.id and
          r.project_id == ^data.project_id and r.user_id == ^data.user_id,
      select: {r, e}
  end

  @doc """
  Resolves the active TaskRun's completed cursor and proves that its source
  step is an incoming edge to `route_step` in the already loaded graph, and
  that the execution, its step and the task share one workflow.

  The returned map is intentionally reused by context construction and the
  atomic route commit so neither phase can independently choose another input.
  """
  @spec resolve(map(), WorkflowStep.t()) :: {:ok, provenance()} | {:error, error()}
  def resolve(data, %WorkflowStep{} = route_step) do
    with {:ok, {task_run, source_execution}} <- fetch_completed_cursor(data),
         {:ok, source_step} <- fetch_source_step(source_execution, data),
         :ok <- validate_incoming_edge(data, source_step.id, route_step.id) do
      {:ok,
       %{
         task_run: task_run,
         source_execution: source_execution,
         source_step: source_step,
         route_step: route_step
       }}
    end
  end

  @doc """
  Rechecks the planned cursor while holding the run and its execution in
  canonical lock order.

  Only the fields that make the decision authoritative are compared: run
  ownership, status and cursor, and the source execution's identity,
  ownership, workflow position, completion and output. Telemetry written to
  the source after planning, such as session logs and usage counters, does not
  invalidate the decision.
  """
  @spec lock_cursor(provenance()) :: {:ok, TaskRun.t()} | {:error, term()}
  def lock_cursor(%{task_run: run, source_execution: source}) do
    with {:ok, locked} <- Lookup.fetch_locked(run.id),
         {:ok, locked} <- Status.validate_dispatchable(locked),
         true <- Map.take(locked, @run_fields) == Map.take(run, @run_fields),
         true <- lock_source(source.id) == Map.take(source, @source_fields) do
      {:ok, locked}
    else
      {:error, _} = error -> error
      false -> {:error, :route_provenance_stale_cursor}
    end
  end

  defp lock_source(id) do
    Repo.one(
      from e in StepExecution,
        where: e.id == ^id,
        lock: "FOR UPDATE",
        select: map(e, ^@source_fields)
    )
  end

  defp fetch_source_step(%StepExecution{step_id: nil}, _data),
    do: {:error, :route_provenance_source_step_not_found}

  defp fetch_source_step(%StepExecution{step_id: step_id, workflow_id: workflow_id}, data) do
    case Map.get(data.steps, step_id) do
      %WorkflowStep{workflow_id: ^workflow_id} = source_step
      when workflow_id == data.task.workflow_id ->
        {:ok, source_step}

      %WorkflowStep{} ->
        {:error, :route_provenance_source_not_in_workflow}

      nil ->
        {:error, :route_provenance_source_step_not_found}
    end
  end

  defp validate_incoming_edge(data, source_step_id, route_step_id) do
    if WorkflowGraph.transition_exists?(data, source_step_id, route_step_id) do
      :ok
    else
      {:error, :route_provenance_no_incoming_transition}
    end
  end
end
