defmodule SacrumWeb.Graphql.Types.EvidenceTypes do
  @moduledoc """
  GraphQL types for replaying historical runs and what each attempt ran with.
  """

  use Absinthe.Schema.Notation

  alias Sacrum.Accounts
  alias SacrumWeb.Graphql.HistoryErrors

  @evidence_fields ~w(
    rendered_config session native_session_id routing source_revision artifacts
  )a

  object :task_run_timeline_page do
    field :entries, non_null(list_of(non_null(:task_run_history_run)))
    field :has_more, non_null(:boolean)

    field :next_cursor, :string do
      description("Pass as beforeCursor for the next older page; null when hasMore is false.")
    end
  end

  enum :evidence_field do
    values(@evidence_fields)
  end

  enum :evidence_unavailable_reason do
    value(:not_applicable, description: "This step type never has the field.")
    value(:not_recorded, description: "Nothing was captured, or not yet.")
  end

  object :unavailable_evidence do
    field :field, non_null(:evidence_field)
    field :reason, non_null(:evidence_unavailable_reason)
  end

  object :execution_session_evidence do
    field :resume_session_id, :string do
      description("Native conversation resumed or forked; null when a new one was started.")
    end

    field :conversation_root_execution_id, non_null(:id)
    field :forked_from_execution_id, :id
  end

  enum :route_destination_type do
    values([:intra_workflow, :inter_workflow])
  end

  object :execution_routing_evidence do
    field :mode, non_null(:string)
    field :config_version, :integer
    field :matched_rule_id, :string
    field :used_default, :boolean
    field :source_execution_id, non_null(:id)
    field :destination_type, :route_destination_type

    field :destination_id, :id do
      description("Step ID for INTRA_WORKFLOW, workflow ID for INTER_WORKFLOW.")
    end

    field :context, :json, description: "The input values the rules read."
    field :session, :json
    field :handoff, :json
  end

  object :artifact_version do
    field :artifact_id, non_null(:id)
    field :revision, non_null(:integer)
    field :filename, non_null(:string)
    field :written_at, non_null(:datetime)
  end

  object :artifact_revision do
    import_fields(:artifact_version)
    field :body, non_null(:string)
    field :producing_execution_id, :id
  end

  object :step_execution_evidence do
    description(
      "What an execution ran with and produced. Each evidence field is null exactly when " <>
        "unavailable lists it with a reason."
    )

    field :step_execution, non_null(:task_run_log_history_execution)

    field :redacted, non_null(:boolean) do
      description("True when a credential was masked in renderedConfig or routing.")
    end

    field :rendered_config, :json do
      description("The step config used, including the rendered prompt, in snake_case.")
    end

    field :session, :execution_session_evidence
    field :native_session_id, :string
    field :routing, :execution_routing_evidence

    field :source_revision, :string do
      description("Commit the location's checkout last reported when the attempt was dispatched.")
    end

    field :artifacts, list_of(non_null(:artifact_version)) do
      description("Artifact versions this execution produced. Read one with artifactRevision.")
    end

    field :unavailable, non_null(list_of(non_null(:unavailable_evidence)))
  end

  object :evidence_queries do
    @desc """
    Project runs in every status, newest first by insertion. Later updates never
    move a run, so a cursor stays valid across a disconnect. taskId narrows to
    one task. rootTaskRunId narrows to a root run and all its descendants.
    """
    field :task_run_timeline, :task_run_timeline_page do
      arg(:project_id, non_null(:uuid4))
      arg(:task_id, :uuid4)
      arg(:root_task_run_id, :uuid4)
      arg(:before_cursor, :string)
      arg(:limit, :integer)

      resolve(fn %{project_id: project_id} = args, %{context: %{current_user: user}} ->
        user.id
        |> Accounts.TaskRuns.list_timeline(project_id,
          cursor: args[:before_cursor],
          limit: args[:limit],
          task_id: args[:task_id],
          root_task_run_id: args[:root_task_run_id]
        )
        |> HistoryErrors.translate()
      end)
    end

    @desc "Original evidence for one execution of a TaskRun, with credentials masked."
    field :step_execution_evidence, :step_execution_evidence do
      arg(:task_run_id, non_null(:uuid4))
      arg(:step_execution_id, non_null(:uuid4))

      resolve(fn %{task_run_id: run_id, step_execution_id: id},
                 %{context: %{current_user: user}} ->
        with {:ok, %{step_execution: execution, evidence: evidence}} <-
               Accounts.TaskRuns.get_execution_evidence(user.id, run_id, id) do
          {:ok, Map.put(evidence_payload(evidence), :step_execution, execution)}
        end
      end)
    end

    @desc "One stored version of an artifact, unaffected by later writes."
    field :artifact_revision, :artifact_revision do
      arg(:artifact_id, non_null(:uuid4))
      arg(:revision, non_null(:integer))

      resolve(fn %{artifact_id: id, revision: revision}, %{context: %{current_user: user}} ->
        Accounts.Artifacts.get_revision(user.id, id, revision)
      end)
    end
  end

  defp evidence_payload(evidence) do
    {available, unavailable} =
      @evidence_fields
      |> Enum.map(&{&1, Map.fetch!(evidence, &1)})
      |> Enum.split_with(&match?({_field, {:ok, _value}}, &1))

    available
    |> Map.new(fn {field, {:ok, value}} -> {field, value} end)
    |> Map.merge(%{
      redacted: evidence.redacted,
      unavailable:
        for({field, {:unavailable, reason}} <- unavailable, do: %{field: field, reason: reason})
    })
  end
end
