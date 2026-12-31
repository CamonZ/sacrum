defmodule Sacrum.Orchestrator.TaskOrchestrator.Commits do
  @moduledoc "Atomic writes that consume one workflow visit and advance its durable cursor."

  import Ecto.Query
  alias Ecto.Multi
  alias Sacrum.Orchestrator.{FSMData, OutputArtifact, WorkflowGraph}
  alias Sacrum.Orchestrator.Routing.WaitChildren
  alias Sacrum.Orchestrator.TaskCompletion.{Commits, Decision}
  alias Sacrum.Orchestrator.TaskRuns.Lookup
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias Sacrum.Repo.TaskWorkflows
  alias Sacrum.Routing.SessionDirective

  @dialyzer {:no_opaque, advance: 5, bypass_stop: 3, persist_session: 3, consume_visit: 6}

  @spec advance(FSMData.t(), struct(), binary(), Decision.decision(), DateTime.t()) ::
          {:ok, map()} | {:error, term()}
  def advance(data, step, target, decision, now \\ DateTime.utc_now()) do
    with :ok <- WorkflowGraph.validate_stop_destination(data, target) do
      position = TaskWorkflows.position_changeset(data.task, data.steps[target], now)

      Multi.new()
      |> Multi.run(:locked_run, fn _, _ -> Lookup.fetch_locked(data.task_run_id) end)
      |> Multi.merge(fn %{locked_run: run} ->
        Multi.new()
        |> consume_visit(data, run, step, decision, now)
        |> Multi.merge(&artifact(data, step, &1))
        |> Multi.update(:task, position)
        |> Commits.apply_decision(run, decision, now)
      end)
      |> transaction()
    end
  end

  defp artifact(data, step, changes) do
    prepared =
      case changes do
        %{waiting_execution: execution} ->
          OutputArtifact.prepare(step, execution.output, execution.id)

        _ ->
          OutputArtifact.prepare_completed(data, step)
      end

    OutputArtifact.append_upsert_multi(Multi.new(), data, prepared)
  end

  @spec bypass_stop(FSMData.t(), binary(), map() | nil) :: {:ok, map()} | {:error, term()}
  def bypass_stop(data, target, entry_session) do
    with :ok <- WorkflowGraph.validate_stop_destination(data, target) do
      Multi.new()
      |> persist_session(data, entry_session)
      |> Multi.update(
        :task,
        TaskWorkflows.position_changeset(data.task, data.steps[target], DateTime.utc_now())
      )
      |> transaction()
    end
  end

  @spec persist_session(Multi.t(), FSMData.t(), map() | nil) :: Multi.t()
  defp persist_session(multi, _data, nil), do: multi

  defp persist_session(multi, data, session) do
    multi
    |> Multi.run(:locked_run, fn _, _ -> Lookup.fetch_locked(data.task_run_id) end)
    |> Multi.update(:task_run, fn %{locked_run: run} ->
      TaskRun.entry_session_changeset(run, SessionDirective.encode(session))
    end)
  end

  defp consume_visit(multi, data, run, %{step_type: :wait_children}, decision, _now) do
    multi
    |> WaitChildren.prepare_advance(data, run, decision)
    |> Multi.update(:waiting_execution, fn _ ->
      ids = data.current_execution.handoff["child_ids"] || []

      children =
        Repo.all(
          from t in Sacrum.Repo.Schemas.Task,
            where: t.parent_id == ^data.task.id and t.id in ^ids,
            order_by: [t.inserted_at, t.id]
        )

      output = WaitChildren.snapshot_output(data.task, children)

      StepExecution.update_changeset(data.current_execution, %{
        status: "completed",
        output: output
      })
    end)
  end

  defp consume_visit(multi, data, run, _step, _decision, now) do
    Multi.run(multi, :completed_cursor, fn repo, _ ->
      claim_completed_cursor(repo, data, run, now)
    end)
  end

  defp transaction(multi) do
    case Repo.transaction(multi) do
      {:ok, changes} -> {:ok, changes}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  # Consume this exact completion under the run lock, including on self-edges.
  defp claim_completed_cursor(
         repo,
         %{current_execution_id: id} = data,
         %TaskRun{latest_step_execution_id: id, status: status} = run,
         now
       )
       when is_binary(id) and status in [:queued, :executing] do
    query =
      from e in StepExecution,
        where:
          e.id == ^id and e.task_run_id == ^run.id and e.step_id == ^data.task.current_step_id and
            e.status == "completed" and is_nil(e.advanced_at)

    case repo.update_all(query, set: [advanced_at: now]) do
      {1, _} -> {:ok, id}
      {0, _} -> {:error, :stale_cursor}
    end
  end

  defp claim_completed_cursor(_repo, _data, _run, _now), do: {:error, :stale_cursor}
end
