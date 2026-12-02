defmodule Sacrum.Orchestrator.TaskRuns.StateTransitions do
  @moduledoc """
  Simple TaskRun status transitions that do not own higher-level orchestration flow.
  """

  alias Ecto.Multi
  alias Sacrum.Orchestrator.TaskRuns.Lookup
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.TaskRuns.Status

  @dialyzer {:no_opaque, transition_if_stoppable: 2}
  @spec transition_if_stoppable(binary(), (TaskRun.t() -> Ecto.Changeset.t())) ::
          {:ok, TaskRun.t() | :unchanged} | {:error, term()}
  def transition_if_stoppable(id, changeset_fun) when is_binary(id) do
    Multi.new()
    |> Multi.run(:locked, fn _, _ -> Lookup.fetch_locked(id) end)
    |> Multi.run(:result, fn repo, %{locked: run} ->
      if Status.stoppable?(run.status),
        do: repo.update(changeset_fun.(run)),
        else: {:ok, :unchanged}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{result: result}} -> {:ok, result}
      {:error, _, reason, _} -> {:error, reason}
    end
  end

  @spec queued_changeset(TaskRun.t(), binary()) :: Ecto.Changeset.t()
  def queued_changeset(%TaskRun{} = task_run, latest_step_execution_id) do
    TaskRun.update_changeset(task_run, %{
      status: :queued,
      latest_step_execution_id: latest_step_execution_id
    })
  end

  @spec waiting_changeset(TaskRun.t(), binary()) :: Ecto.Changeset.t()
  def waiting_changeset(%TaskRun{} = task_run, latest_step_execution_id) do
    TaskRun.update_changeset(task_run, %{
      status: :waiting,
      latest_step_execution_id: latest_step_execution_id
    })
  end

  @spec completed_changeset(TaskRun.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def completed_changeset(run, attrs \\ %{}, now \\ DateTime.utc_now()),
    do: terminal_changeset(run, :completed, attrs, now)

  @spec stopped_changeset(TaskRun.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def stopped_changeset(run, attrs \\ %{}, now \\ DateTime.utc_now()),
    do: terminal_changeset(run, :stopped, attrs, now)

  @spec failed_changeset(TaskRun.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def failed_changeset(run, attrs \\ %{}, now \\ DateTime.utc_now()),
    do: terminal_changeset(run, :failed, attrs, now)

  @spec retry_exhausted_changeset(TaskRun.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def retry_exhausted_changeset(run, attrs \\ %{}, now \\ DateTime.utc_now()),
    do: failed_changeset(run, Map.put(attrs, :outcome_kind, "retry_exhausted"), now)

  @spec run_boundary_changeset(TaskRun.t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def run_boundary_changeset(run, attrs \\ %{}, now \\ DateTime.utc_now()) do
    attrs = attrs |> Map.put(:outcome_kind, "run_boundary") |> Map.put_new(:outcome_context, %{})
    stopped_changeset(run, attrs, now)
  end

  defp terminal_changeset(%TaskRun{} = run, target, attrs, %DateTime{} = now)
       when is_map(attrs) do
    TaskRun.update_changeset(run, Map.merge(attrs, %{status: target, ended_at: now}))
  end
end
