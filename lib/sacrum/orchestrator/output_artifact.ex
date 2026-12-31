defmodule Sacrum.Orchestrator.OutputArtifact do
  @moduledoc "Prepares structured output and appends its scoped task artifact write to a transition."

  import Ecto.Query

  alias Ecto.Multi
  alias Sacrum.Orchestrator.{FSMData, OutputValidator, PersistenceOptions}
  alias Sacrum.Repo
  alias Sacrum.Repo.{ArtifactLinks, Artifacts}
  alias Sacrum.Repo.Schemas.{StepExecution, Task, WorkflowStep}

  defguardp scoped_task(data)
            when is_binary(data.user_id) and is_binary(data.project_id) and
                   is_binary(data.task.id)

  @type prepared ::
          {:ok,
           :skip
           | %{logical_name: String.t(), body: binary(), execution_id: Ecto.UUID.t() | nil}}
          | {:error, term()}

  @doc "Validates output for persistence. `execution_id` names its producer when known."
  @spec prepare(WorkflowStep.t(), term(), Ecto.UUID.t() | nil) :: prepared()
  def prepare(%WorkflowStep{} = step, raw_output, execution_id \\ nil) do
    case PersistenceOptions.artifact_logical_name(step.persistence_options) do
      nil -> {:ok, :skip}
      name -> prepare_named(name, WorkflowStep.output_schema(step), raw_output, execution_id)
    end
  end

  defp prepare_named(_name, schema, _output, _execution_id) when not is_map(schema),
    do: {:error, :missing_output_schema}

  defp prepare_named(_name, _schema, output, _execution_id) when not is_binary(output),
    do: {:error, :missing_output}

  defp prepare_named(name, schema, output, execution_id) do
    with {:ok, value} <- OutputValidator.decode_and_validate(output, schema),
         {:ok, body} <- Jason.encode(value) do
      {:ok, %{logical_name: name, body: body, execution_id: execution_id}}
    else
      {:error, %Jason.DecodeError{}} -> {:error, :invalid_json}
      {:error, _} = error -> error
    end
  end

  @spec prepare_completed(FSMData.t(), WorkflowStep.t()) :: prepared()
  def prepare_completed(data, step) do
    if PersistenceOptions.artifact_logical_name(step.persistence_options) do
      case fetch_completed_execution(data, step) do
        nil -> {:error, :completed_execution_not_found}
        execution -> prepare(step, execution.output, execution.id)
      end
    else
      {:ok, :skip}
    end
  end

  defp fetch_completed_execution(data, step)
       when scoped_task(data) and is_binary(data.task_run_id) and is_binary(step.id) do
    query = completed_executions(data, step)

    case data.current_execution_id do
      nil -> Repo.one(query)
      id -> Repo.one(where(query, [e], e.id == ^id))
    end
  end

  defp fetch_completed_execution(_data, _step), do: nil

  defp completed_executions(data, step) do
    from e in StepExecution,
      where:
        e.user_id == ^data.user_id and e.project_id == ^data.project_id and
          e.task_id == ^data.task.id and e.task_run_id == ^data.task_run_id and
          e.step_id == ^step.id and e.status == "completed",
      select: %{id: e.id, output: e.output},
      order_by: [desc: e.inserted_at, desc: e.id],
      limit: 1
  end

  @spec append_upsert_multi(Multi.t(), FSMData.t(), prepared(), term()) :: Multi.t()
  def append_upsert_multi(multi, data, prepared, operation \\ :output_artifact)

  def append_upsert_multi(multi, _data, {:ok, :skip}, _operation), do: multi

  def append_upsert_multi(multi, _data, {:error, reason}, operation),
    do: Multi.error(multi, operation, reason)

  def append_upsert_multi(multi, data, {:ok, %{logical_name: name} = output}, operation)
      when scoped_task(data) do
    Multi.run(multi, operation, fn repo, _changes ->
      # Serialize even the first write, when there is no link row to lock yet.
      scope =
        from t in Task,
          where:
            t.id == ^data.task.id and t.user_id == ^data.user_id and
              t.project_id == ^data.project_id,
          select: t.id,
          lock: "FOR UPDATE"

      case repo.one(scope) do
        nil -> {:error, :subject_scope_mismatch}
        task_id -> upsert(data, task_id, name, output)
      end
    end)
  end

  def append_upsert_multi(multi, _data, {:ok, %{}}, operation),
    do: Multi.error(multi, operation, :subject_scope_mismatch)

  defp upsert(%{user_id: user, project_id: project}, task_id, name, output) do
    attrs = %{filename: name <> ".json", body: output.body}

    case Artifacts.get_for_subject_by_logical_name(user, project, "task", task_id, name) do
      {:ok, artifact} ->
        Artifacts.update(artifact, attrs, output.execution_id)

      {:error, :not_found} ->
        link_attrs = %{subject_type: "task", subject_id: task_id, logical_name: name}

        with {:ok, artifact} <- Artifacts.insert(user, project, attrs, output.execution_id),
             {:ok, _link} <- ArtifactLinks.insert(user, project, artifact.id, link_attrs) do
          {:ok, artifact}
        end
    end
  end
end
