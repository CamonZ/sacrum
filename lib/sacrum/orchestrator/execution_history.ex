defmodule Sacrum.Orchestrator.ExecutionHistory do
  @moduledoc """
  Builds a nearest-first prompt history from executions in the validated TaskRun.
  At most 100 prior executions enter the history. The last completed output and
  the current step's terminal counts cover the entire run. The current execution
  cannot supply its own previous output.
  """

  import Ecto.Query
  require Logger

  alias Sacrum.Orchestrator.OutputValidator
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, Task, TaskRun}

  @history_limit 100

  @spec build_execution_data(Task.t(), StepExecution.t(), TaskRun.t()) :: map()
  def build_execution_data(task, execution, task_run) do
    scope =
      from(e in StepExecution,
        where:
          e.user_id == ^task.user_id and e.project_id == ^task.project_id and
            e.task_id == ^task.id and e.task_run_id == ^task_run.id
      )

    visible =
      from(e in scope,
        where: ^prior_predicate(execution),
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: @history_limit,
        select: %{id: e.id}
      )

    # Materialize only the limited IDs. Fetch their payloads by primary key.
    # A single summary row represents the remaining executions, including any
    # newer than a persisted cursor. Its payload is their latest completion.
    visible_ids = from(h in "visible_history", select: h.id)

    kept =
      from(e in projected(scope),
        where: e.id in subquery(visible_ids),
        select_merge: %{visible: true, remaining_completed: 0, remaining_failed: 0}
      )

    others = hidden_summary(scope, visible_ids, execution)
    combined = union_all(kept, ^others)

    ordered = from(r in subquery(combined), order_by: [desc: r.inserted_at, desc: r.id])
    query = with_cte(ordered, "visible_history", as: ^visible)
    data = build(Repo.all(query), execution)

    for diagnostic <- data.diagnostics do
      Logger.warning(
        "Structured output decode failed for task #{task.id}, run #{task_run.id}, " <>
          "step #{execution.step_id}, source execution #{diagnostic.execution_id}: #{diagnostic.reason}"
      )
    end

    data
  end

  defp projected(scope) do
    from(e in scope,
      select: %{
        id: e.id,
        step_id: e.step_id,
        step_name: e.step_name,
        status: e.status,
        output: e.output,
        duration_ms: e.duration_ms,
        inserted_at: e.inserted_at,
        # Mirror WorkflowStep.output_schema/1 without transferring each step's config JSONB.
        structured?:
          type(
            fragment(
              """
              CASE WHEN ? = 'structured_inference'
                THEN jsonb_typeof(?->'questions') = 'object' AND ?->'questions' <> '{}'::jsonb
                ELSE jsonb_typeof(?->'output_schema') = 'object' END
              """,
              e.step_type,
              e.config,
              e.config,
              e.config
            ),
            :boolean
          )
      }
    )
  end

  defp hidden_summary(scope, visible_ids, execution) do
    same_step = matching_step(execution)
    completed = dynamic([e], over(filter(count(), ^same_step and e.status == "completed"), []))
    failed = dynamic([e], over(filter(count(), ^same_step and e.status == "failed"), []))

    summary =
      from(e in projected(scope),
        where: e.status in ["completed", "failed"] and e.id not in subquery(visible_ids),
        order_by: ^[desc: previous_candidate(execution), desc: :inserted_at, desc: :id],
        limit: 1,
        select_merge: ^%{visible: false, remaining_completed: completed, remaining_failed: failed}
      )

    from(r in subquery(summary), select: r)
  end

  defp prior_predicate(%{id: id, inserted_at: timestamp})
       when is_binary(id) and not is_nil(timestamp) do
    dynamic([e], e.inserted_at < ^timestamp or (e.inserted_at == ^timestamp and e.id < ^id))
  end

  defp prior_predicate(_), do: dynamic(true)

  defp previous_candidate(%{id: nil}), do: dynamic([e], e.status == "completed")
  defp previous_candidate(%{id: id}), do: dynamic([e], e.status == "completed" and e.id != ^id)

  defp matching_step(%{step_id: id, step_name: name}) do
    dynamic(
      [e],
      e.step_id == type(^id, :binary_id) or
        (is_nil(e.step_id) and e.step_name == type(^name, :string))
    )
  end

  @doc "Folds projected rows in nearest-first order, reporting malformed structured output by execution ID."
  @spec build([map()], StepExecution.t()) :: map()
  def build(rows, execution) do
    data = %{history: [], diagnostics: [], completed_count: 0, failed_count: 0}

    data =
      if is_map(execution.handoff), do: Map.put(data, :handoff, execution.handoff), else: data

    data = Enum.reduce(rows, data, &add_row(&1, &2, execution))

    Map.merge(data, %{
      history: Enum.reverse(data.history),
      diagnostics: Enum.reverse(data.diagnostics),
      run_count: data.completed_count + data.failed_count
    })
  end

  defp add_row(row, data, execution) do
    visible? = row.visible

    previous? =
      row.status == "completed" and row.id != execution.id and not Map.has_key?(data, :previous)

    data = add_counts(row, data, execution)

    if visible? or previous? do
      {output, data} = decode(row, data)
      data = if previous?, do: Map.put(data, :previous, %{output: output}), else: data

      if visible? do
        entry =
          Map.take(row, [:id, :step_id, :step_name, :status, :output, :duration_ms, :inserted_at])

        %{data | history: [Map.put(entry, :typed_output, output) | data.history]}
      else
        data
      end
    else
      data
    end
  end

  defp add_counts(%{visible: false} = row, data, _execution) do
    %{
      data
      | completed_count: data.completed_count + row.remaining_completed,
        failed_count: data.failed_count + row.remaining_failed
    }
  end

  defp add_counts(row, data, execution) do
    if (not is_nil(row.step_id) and row.step_id == execution.step_id) or
         (is_nil(row.step_id) and row.step_name == execution.step_name) do
      case row.status do
        "completed" -> %{data | completed_count: data.completed_count + 1}
        "failed" -> %{data | failed_count: data.failed_count + 1}
        _ -> data
      end
    else
      data
    end
  end

  defp decode(%{structured?: true, output: output, id: id}, data) when is_binary(output) do
    case OutputValidator.decode_and_validate(output, nil) do
      {:ok, decoded} ->
        {decoded, data}

      {:error, %Jason.DecodeError{}} ->
        {output,
         %{data | diagnostics: [%{execution_id: id, reason: :invalid_json} | data.diagnostics]}}
    end
  end

  defp decode(row, data), do: {row.output, data}
end
