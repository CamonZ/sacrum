defmodule Sacrum.Repo.StepExecutions do
  @moduledoc """
  Operations for step execution audit trail.

  ## Error Contract

  - `get/1` returns `{:ok, execution}` or `{:error, :not_found}`
  - `get!/1` returns execution or raises
  - `get_by/1` returns `{:ok, execution}` or `{:error, :not_found}`
  - `all/0` returns `[execution]`
  - `insert/1` returns `{:ok, execution}` or `{:error, changeset}`

  ## Preload Strategy

  Preloading is managed by callers. No automatic preloads are applied in this module.
  """

  use Sacrum.GenericRepo, schema: Sacrum.Repo.Schemas.StepExecution

  import Ecto.Query
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}

  @doc "Completed executions for this task's visits to a particular step."
  @spec completed_visits(Sacrum.Repo.Schemas.Task.t(), binary()) :: Ecto.Query.t()
  def completed_visits(task, step_id) do
    from(e in StepExecution,
      where:
        e.user_id == ^task.user_id and e.project_id == ^task.project_id and
          e.task_id == ^task.id and e.step_id == ^step_id and e.status == "completed"
    )
  end

  @doc "Locks the parent run before the execution, in the same order as stop. Requires a transaction."
  @spec lock_with_task_run(Ecto.Query.t()) :: StepExecution.t() | nil
  def lock_with_task_run(query) do
    run_id = select(query, [e], e.task_run_id)
    run = Repo.one(from r in TaskRun, where: r.id in subquery(run_id), lock: "FOR UPDATE")

    case Repo.one(lock(query, "FOR UPDATE")) do
      nil -> nil
      execution -> %{execution | task_run: run}
    end
  end

  @doc """
  Insert a new step execution with user_id.
  Extracts task_id and project_id from attrs.
  """
  @spec insert(String.t(), map()) :: {:ok, StepExecution.t()} | {:error, Ecto.Changeset.t()}
  def insert(user_id, attrs) when is_binary(user_id) and is_map(attrs) do
    task_id = Map.get(attrs, "task_id") || Map.get(attrs, :task_id)
    project_id = Map.get(attrs, "project_id") || Map.get(attrs, :project_id)

    %StepExecution{user_id: user_id, task_id: task_id, project_id: project_id}
    |> StepExecution.create_changeset(attrs)
    |> Repo.insert()
  end

  defoverridable insert: 2

  @doc "Commands still awaiting a durable receipt on this daemon's active run cursors."
  @spec pending_run_steps(Ecto.UUID.t(), Ecto.UUID.t()) :: [map()]
  def pending_run_steps(user_id, daemon_id) do
    query =
      from(e in StepExecution,
        join: r in TaskRun,
        on: r.latest_step_execution_id == e.id and r.id == e.task_run_id,
        join: t in assoc(e, :task),
        join: s in assoc(e, :step),
        where: is_nil(r.actual_daemon_id) or r.actual_daemon_id == ^daemon_id,
        where: r.status == :executing and r.user_id == ^user_id and r.task_id == t.id,
        where:
          e.user_id == ^user_id and t.user_id == ^user_id and t.workspace_daemon_id == ^daemon_id,
        where:
          e.status == "started" and
            e.step_type in [:llm_inference, :execute, :structured_inference],
        select: %{execution: e, task: t, step: s}
      )

    Repo.all(query)
  end
end
