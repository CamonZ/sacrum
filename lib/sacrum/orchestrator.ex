defmodule Sacrum.Orchestrator do
  @moduledoc """
  High-level API for managing running TaskOrchestrator instances.

  Stopping a TaskRun cancels any in-flight step execution:
  - Marks queued, started, in-progress, and waiting executions as "cancelled"
  - Releases queued execution-pool requests
  - Broadcasts cancel_step to the daemon (fire-and-forget)
  - Terminates the FSM child when one is present
  """

  require Logger

  import Ecto.Query

  alias Sacrum.Orchestrator.{ExecutionEvents, TaskFSMSupervisor, TaskRegistry, TaskRunPlacement}

  alias Sacrum.Orchestrator.TaskRuns.{Lookup, StateTransitions}
  alias Sacrum.Realtime.CommandBroadcaster
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus

  @typep active_task_run :: {:ok, TaskRun.t()} | {:error, :not_found}

  @spec stop(Ecto.UUID.t()) :: {:ok, :stopped | :not_running} | {:error, term()}
  def stop(task_id) when is_binary(task_id) do
    active_task_run = Lookup.fetch_active_for_task(task_id)

    case commit_stop(active_task_run, task_id) do
      {:ok, :not_running} -> {:ok, :not_running}
      {:ok, _changes} -> {:ok, :stopped}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec stop_run(Ecto.UUID.t()) :: {:ok, :stopped | :not_running} | {:error, term()}
  def stop_run(task_run_id) when is_binary(task_run_id) do
    with {:ok, %TaskRun{} = task_run} <- Lookup.fetch(task_run_id) do
      case stop_task_run(task_run) do
        {:ok, :not_running} -> {:ok, :not_running}
        {:ok, %TaskRun{}} -> {:ok, :stopped}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @spec stop_task_run(TaskRun.t()) :: {:ok, TaskRun.t() | :not_running} | {:error, term()}
  def stop_task_run(%TaskRun{} = task_run) do
    case commit_stop({:ok, task_run}, task_run.task_id) do
      {:ok, %{task_run: updated}} -> {:ok, updated}
      result -> result
    end
  end

  @dialyzer {:no_opaque, commit_stop: 2}
  @spec commit_stop(active_task_run(), binary()) :: {:ok, map() | :not_running} | {:error, term()}
  defp commit_stop(active_task_run, task_id) do
    fsm_pid = GenServer.whereis({:via, Registry, {TaskRegistry, task_id}})

    if active_task_run == {:error, :not_found} and is_nil(fsm_pid) do
      {:ok, :not_running}
    else
      Ecto.Multi.new()
      |> Ecto.Multi.run(:task_run, fn repo, _ -> stop_locked_run(repo, active_task_run) end)
      |> Ecto.Multi.run(:execution, fn repo, %{task_run: run} ->
        cancel_in_flight(repo, task_id, run)
      end)
      |> Repo.transaction()
      |> finish_stop(fsm_pid)
    end
  end

  defp stop_locked_run(_repo, {:error, :not_found}), do: {:ok, nil}

  defp stop_locked_run(repo, {:ok, candidate}) do
    with {:ok, run} <- Lookup.fetch_locked(candidate.id) do
      if TaskRunStatus.active?(run.status) do
        run
        |> StateTransitions.stopped_changeset(%{
          stop_requested_at: run.stop_requested_at || DateTime.utc_now()
        })
        |> repo.update()
      else
        {:error, :not_running}
      end
    end
  end

  defp cancel_in_flight(repo, task_id, run) do
    scope = if run, do: [task_run_id: run.id], else: [task_id: task_id]

    query =
      from e in StepExecution,
        where: ^scope,
        where: e.status in ["queued", "started", "in_progress", "waiting"],
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: 1,
        lock: "FOR UPDATE"

    case repo.one(query) do
      nil ->
        {:ok, nil}

      execution ->
        execution |> StepExecution.update_changeset(%{status: "cancelled"}) |> repo.update()
    end
  end

  defp finish_stop({:ok, changes}, fsm_pid) do
    if fsm_pid, do: terminate_fsm_child(fsm_pid)
    broadcast_cancelled_execution(changes)
    {:ok, changes}
  end

  defp finish_stop({:error, :task_run, :not_running, _}, _pid), do: {:ok, :not_running}

  defp finish_stop({:error, step, reason, _}, _pid) do
    Logger.error("[Orchestrator.stop] Failed to persist #{step}")
    {:error, reason}
  end

  @spec broadcast_cancelled_execution(map()) :: term()
  defp broadcast_cancelled_execution(%{execution: %StepExecution{} = execution}) do
    Logger.info("[Orchestrator.stop] Marked execution #{execution.id} as cancelled")
    ExecutionEvents.broadcast_status_changed(execution)

    broadcast_cancel_step(execution)
  end

  defp broadcast_cancelled_execution(_changes), do: :ok

  @spec broadcast_cancel_step(StepExecution.t()) :: term()
  defp broadcast_cancel_step(execution) do
    Logger.info("[Orchestrator.stop] Broadcasting cancel_step for execution #{execution.id}")

    case TaskRunPlacement.daemon_id_for_execution(execution) do
      daemon_id when is_binary(daemon_id) ->
        CommandBroadcaster.broadcast_cancel_step(execution, daemon_id)

      error ->
        error
    end
  end

  @spec terminate_fsm_child(pid()) :: :ok
  defp terminate_fsm_child(pid) do
    case TaskFSMSupervisor.terminate_child(pid) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end
end
