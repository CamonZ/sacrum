defmodule Sacrum.Repo.StepAttempts do
  @moduledoc """
  Numbers a run's executions within each visit to a step.

  Like the orchestrator's retry policy, an execution retries the one before it
  when that execution failed at the same step. Any other execution starts a new
  visit at attempt 1, so returning to a step through a loop is not a retry.
  Deleting a step clears its executions' `step_id`, leaving the name to match.
  """

  import Ecto.Query

  alias Sacrum.Repo.Schemas.StepExecution

  @doc "Joins `:attempt` to a query whose `:execution` binding holds the run's executions."
  @spec join_run(Ecto.Query.t(), String.t()) :: Ecto.Query.t()
  def join_run(query, task_run_id) do
    from [execution: e] in query,
      join: a in subquery(numbered(task_run_id)),
      on: a.id == e.id,
      as: :attempt
  end

  defp numbered(task_run_id) do
    steps =
      from e in StepExecution,
        where: e.task_run_id == ^task_run_id,
        select: %{
          id: e.id,
          status: e.status,
          inserted_at: e.inserted_at,
          step: fragment("COALESCE(?::text, ?)", e.step_id, e.step_name)
        }

    retries =
      from s in subquery(steps),
        windows: [run: [order_by: [s.inserted_at, s.id]]],
        select: %{
          id: s.id,
          inserted_at: s.inserted_at,
          previous_id: over(lag(s.id), :run),
          retry:
            coalesce(
              over(lag(s.status), :run) == "failed" and over(lag(s.step), :run) == s.step,
              false
            )
        }

    visits =
      from r in subquery(retries),
        windows: [run: [order_by: [r.inserted_at, r.id]]],
        select: %{
          id: r.id,
          inserted_at: r.inserted_at,
          retry_of_execution_id: fragment("CASE WHEN ? THEN ? END", r.retry, r.previous_id),
          visit: over(filter(count(), not r.retry), :run)
        }

    from v in subquery(visits),
      windows: [visit: [partition_by: v.visit, order_by: [v.inserted_at, v.id]]],
      select: %{
        id: v.id,
        attempt: over(row_number(), :visit),
        retry_of_execution_id: type(v.retry_of_execution_id, :binary_id)
      }
  end
end
