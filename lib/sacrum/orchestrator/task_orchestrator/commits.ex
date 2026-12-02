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
  alias Sacrum.Repo.{TaskHierarchy, TaskWorkflows}
  alias Sacrum.Routing.SessionDirective

  @dialyzer {:no_opaque, advance: 4, bypass_stop: 3, persist_session: 3}

  @spec advance(FSMData.t(), struct(), binary(), Decision.decision()) ::
          {:ok, map()} | {:error, term()}
  def advance(data, step, target, decision) do
    with :ok <- WorkflowGraph.validate_stop_destination(data, target) do
      Multi.new()
      |> Multi.run(:transition, fn _, _ -> prepare_visit(data, step, decision) end)
      |> Multi.merge(fn %{transition: changes} -> artifact(data, step, changes) end)
      |> advance_task(data.task, target)
      |> Commits.apply_decision(data, decision)
      |> transaction()
      |> case do
        {:ok, changes} -> {:ok, Map.merge(changes.transition, changes)}
        error -> error
      end
    end
  end

  defp artifact(data, step, changes) do
    prepared =
      case changes do
        %{waiting_execution: execution} -> OutputArtifact.prepare(step, execution.output)
        _ -> OutputArtifact.prepare_completed(data, step)
      end

    OutputArtifact.append_upsert_multi(Multi.new(), data, prepared)
  end

  @spec bypass_stop(FSMData.t(), binary(), map() | nil) :: {:ok, map()} | {:error, term()}
  def bypass_stop(data, target, entry_session) do
    with :ok <- WorkflowGraph.validate_stop_destination(data, target) do
      Multi.new()
      |> persist_session(data, entry_session)
      |> advance_task(data.task, target)
      |> transaction()
    end
  end

  @spec advance_task(Multi.t(), struct(), binary()) :: Multi.t()
  defp advance_task(multi, task, target) do
    Multi.run(multi, :task, fn repo, _ ->
      with {:ok, changeset} <-
             TaskWorkflows.advance_to_step_changeset(task, target, skip_orchestrator_check: true),
           do: repo.update(changeset)
    end)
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

  defp prepare_visit(data, %{step_type: :wait_children}, decision) do
    with {:ok, changes} <- WaitChildren.prepare_advance(data, decision),
         do: complete_waiting(data, changes)
  end

  defp prepare_visit(data, _, _) do
    with :ok <- claim_completed_cursor(data), do: {:ok, %{}}
  end

  defp complete_waiting(%{current_execution: nil}, changes), do: {:ok, changes}

  defp complete_waiting(data, changes) do
    children = TaskHierarchy.get_children(data.task)
    output = WaitChildren.snapshot_output(data.task, children)

    update =
      StepExecution.update_changeset(data.current_execution, %{
        status: "completed",
        output: output
      })

    with {:ok, execution} <- Repo.update(update),
         do: {:ok, Map.put(changes, :waiting_execution, execution)}
  end

  defp transaction(multi) do
    case Repo.transaction(multi) do
      {:ok, changes} -> {:ok, changes}
      {:error, _, reason, _} -> {:error, reason}
    end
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
end
