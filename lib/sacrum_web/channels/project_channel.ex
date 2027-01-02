defmodule SacrumWeb.ProjectChannel do
  use Phoenix.Channel

  import Ecto.Query, only: [from: 2]

  alias Sacrum.Accounts.{Projects, TaskRuns, Tasks}
  alias Sacrum.Realtime.ProjectChannelCdcContract
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{ArtifactLinkMetadata, ChatCatalogEntry, Project, Task, WorkflowStep}
  alias Sacrum.ReviewThreads.Projection, as: ReviewThreadProjection
  alias Sacrum.TaskRuns.RunControls
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus

  @valid_client_types ~w(default daemon)
  @daemon_events ProjectChannelCdcContract.daemon_event_names()
  @default_events ProjectChannelCdcContract.regular_event_names()
  @schema_version 1

  intercept(@default_events ++ @daemon_events)

  @spec default_client_event_names() :: [String.t()]
  def default_client_event_names, do: @default_events

  @spec daemon_event_names() :: [String.t()]
  def daemon_event_names, do: @daemon_events

  @spec intercepted_event_names() :: [String.t()]
  def intercepted_event_names, do: @default_events ++ @daemon_events

  @impl true
  def join(_topic, _params, %{assigns: %{principal: %{type: :daemon}}}),
    do: {:error, %{reason: "forbidden"}}

  def join("project:" <> project_id, params, socket) do
    user = socket.assigns.current_user
    client_type = validate_client_type(params)

    case Projects.get_by(user.id, conditions: [id: project_id]) do
      {:ok, project} ->
        # Register daemon with the DaemonRegistry if client_type is daemon
        if client_type == "daemon" do
          Sacrum.DaemonRegistry.register_daemon(project_id)
        end

        {:ok,
         socket
         |> assign(:project, project)
         |> assign(:client_type, client_type)
         |> assign(:observe_runs, params["run_projection"] == 2)}

      {:error, :not_found} ->
        {:error, %{reason: "not found"}}
    end
  end

  defp validate_client_type(params) do
    client_type = Map.get(params, "client_type", "default")
    if client_type in @valid_client_types, do: client_type, else: "default"
  end

  @impl true
  def terminate(_reason, socket) do
    # Unregister daemon when it disconnects
    if Map.get(socket.assigns, :client_type) == "daemon" do
      project_id = socket.assigns.project.id
      Sacrum.DaemonRegistry.unregister_daemon(project_id)
    end

    :ok
  end

  @impl true
  def handle_out(event, payload, socket) do
    if should_push?(socket.assigns.client_type, event) do
      push(socket, event, observer_payload(socket.assigns, event, payload))
    end

    {:noreply, socket}
  end

  defp observer_payload(
         %{observe_runs: true, current_user: user, project: project},
         event,
         payload
       )
       when event in ["task_run_created", "task_run_updated"] do
    observation = TaskRuns.observation(user.id, project.id, payload.id)
    Map.merge(payload, %{schema_version: 2, placement: observation})
  end

  defp observer_payload(
         %{observe_runs: true, current_user: user, project: project},
         event,
         payload
       )
       when event in ["task_created", "task_updated"] do
    request = Tasks.placement_request(user.id, project.id, payload.id)
    Map.merge(payload, %{schema_version: 2, placement: request})
  end

  defp observer_payload(_, _, payload), do: payload

  defp should_push?(client_type, event) do
    case client_type do
      "default" -> event not in @daemon_events
      "daemon" -> event in @daemon_events
      _ -> false
    end
  end

  # Task broadcasts

  @spec broadcast_task_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_created(project_id, task) do
    broadcast_project(project_id, "task_created", task_payload(task), task)
  end

  @spec broadcast_task_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_updated(project_id, task) do
    broadcast_project(
      project_id,
      "task_updated",
      task_updated_payload(task),
      task
    )
  end

  @spec broadcast_task_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_deleted(project_id, task) do
    broadcast_project(
      project_id,
      "task_deleted",
      task_deleted_payload(task),
      task
    )
  end

  @spec broadcast_task_parent_changed(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_parent_changed(project_id, payload) do
    broadcast_project(
      project_id,
      "task_parent_changed",
      task_parent_changed_payload(payload),
      payload
    )
  end

  # Task dependency broadcasts

  @spec broadcast_task_dependency_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_dependency_created(project_id, dependency) do
    broadcast_task_dependency(project_id, "task_dependency_created", dependency)
  end

  @spec broadcast_task_dependency_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_dependency_deleted(project_id, dependency) do
    broadcast_task_dependency(project_id, "task_dependency_deleted", dependency)
  end

  # The blocker's project shows the edge too. Account clients already get it once.
  defp broadcast_task_dependency(project_id, event, dependency) do
    payload = task_dependency_payload(dependency)
    blocker_project_id = dependency.depends_on_project_id

    if blocker_project_id != project_id,
      do: SacrumWeb.Endpoint.broadcast("project:#{blocker_project_id}", event, payload)

    broadcast_project(project_id, event, payload, dependency)
  end

  # Workflow broadcasts

  @spec broadcast_workflow_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_workflow_created(project_id, workflow) do
    broadcast_project(
      project_id,
      "workflow_created",
      workflow_entity_payload(workflow),
      workflow
    )
  end

  @spec broadcast_workflow_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_workflow_updated(project_id, workflow) do
    broadcast_project(
      project_id,
      "workflow_updated",
      workflow_entity_payload(workflow),
      workflow
    )
  end

  @spec broadcast_workflow_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_workflow_deleted(project_id, workflow) do
    broadcast_project(
      project_id,
      "workflow_deleted",
      version_payload(%{id: workflow.id}),
      workflow
    )
  end

  # Step broadcasts

  @spec broadcast_step_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_created(project_id, step) do
    broadcast_project(
      project_id,
      "step_created",
      step_payload(step),
      step
    )
  end

  @spec broadcast_step_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_updated(project_id, step) do
    broadcast_project(
      project_id,
      "step_updated",
      step_payload(step),
      step
    )
  end

  @spec broadcast_step_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_deleted(project_id, step) do
    broadcast_project(
      project_id,
      "step_deleted",
      version_payload(%{id: step.id, workflow_id: step.workflow_id}),
      step
    )
  end

  # Step transition broadcasts

  @spec broadcast_step_transition_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_transition_created(project_id, transition) do
    broadcast_project(
      project_id,
      "step_transition_created",
      step_transition_payload(transition),
      transition
    )
  end

  @spec broadcast_step_transition_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_transition_updated(project_id, transition) do
    broadcast_project(
      project_id,
      "step_transition_updated",
      step_transition_payload(transition),
      transition
    )
  end

  @spec broadcast_step_transition_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_transition_deleted(project_id, transition) do
    broadcast_project(
      project_id,
      "step_transition_deleted",
      step_transition_payload(transition),
      transition
    )
  end

  # Workflow transition broadcasts

  @spec broadcast_workflow_transition_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_workflow_transition_created(project_id, transition) do
    broadcast_project(
      project_id,
      "workflow_transition_created",
      workflow_transition_payload(transition),
      transition
    )
  end

  @spec broadcast_workflow_transition_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_workflow_transition_deleted(project_id, transition) do
    broadcast_project(
      project_id,
      "workflow_transition_deleted",
      workflow_transition_payload(transition),
      transition
    )
  end

  # Step execution broadcasts

  @spec broadcast_step_execution_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_execution_created(project_id, execution) do
    broadcast_project(
      project_id,
      "step_execution_created",
      step_execution_payload(execution),
      execution
    )
  end

  @spec broadcast_step_execution_status_changed(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_step_execution_status_changed(project_id, execution) do
    broadcast_project(
      project_id,
      "step_execution_status_changed",
      step_execution_payload(execution),
      execution
    )
  end

  # TaskRun broadcasts

  @spec broadcast_task_run_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_run_created(project_id, task_run) do
    broadcast_project(
      project_id,
      "task_run_created",
      task_run_payload(task_run),
      task_run
    )
  end

  @spec broadcast_task_run_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_run_updated(project_id, task_run) do
    broadcast_project(
      project_id,
      "task_run_updated",
      task_run_payload(task_run),
      task_run
    )
  end

  @spec broadcast_task_run_step_changed(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_run_step_changed(project_id, payload) do
    broadcast_project(
      project_id,
      "task_run_step_changed",
      task_run_step_changed_payload(payload),
      payload
    )
  end

  @spec broadcast_task_step_changed(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_task_step_changed(project_id, payload) do
    broadcast_project(
      project_id,
      "task_step_changed",
      task_step_changed_payload(payload),
      payload
    )
  end

  # Session log broadcasts

  @spec broadcast_session_log_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_session_log_created(project_id, log) do
    broadcast_project(
      project_id,
      "session_log_created",
      session_log_payload(log),
      log
    )
  end

  # Section broadcasts

  @spec broadcast_section_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_section_created(project_id, section) do
    broadcast_project(
      project_id,
      "section_created",
      section_payload(section),
      section
    )
  end

  @spec broadcast_section_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_section_updated(project_id, section) do
    broadcast_project(
      project_id,
      "section_updated",
      section_payload(section),
      section
    )
  end

  @spec broadcast_section_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_section_deleted(project_id, section) do
    broadcast_project(
      project_id,
      "section_deleted",
      version_payload(%{id: section.id, task_id: section.task_id}),
      section
    )
  end

  # Code ref broadcasts

  @spec broadcast_code_ref_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_code_ref_created(project_id, code_ref) do
    broadcast_project(
      project_id,
      "code_ref_created",
      code_ref_payload(code_ref),
      code_ref
    )
  end

  @spec broadcast_code_ref_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_code_ref_updated(project_id, code_ref) do
    broadcast_project(
      project_id,
      "code_ref_updated",
      code_ref_payload(code_ref),
      code_ref
    )
  end

  @spec broadcast_code_ref_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_code_ref_deleted(project_id, code_ref) do
    broadcast_project(
      project_id,
      "code_ref_deleted",
      code_ref_payload(code_ref),
      code_ref
    )
  end

  # Artifact broadcasts

  @spec broadcast_artifact_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_artifact_created(project_id, artifact) do
    broadcast_project(
      project_id,
      "artifact_created",
      artifact_payload(artifact),
      artifact
    )
  end

  @spec broadcast_artifact_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_artifact_updated(project_id, artifact) do
    broadcast_project(
      project_id,
      "artifact_updated",
      artifact_payload(artifact),
      artifact
    )
  end

  @spec broadcast_artifact_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_artifact_deleted(project_id, artifact) do
    broadcast_project(
      project_id,
      "artifact_deleted",
      artifact_payload(artifact),
      artifact
    )
  end

  @spec broadcast_artifact_link_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_artifact_link_created(project_id, artifact_link) do
    broadcast_project(
      project_id,
      "artifact_link_created",
      artifact_link_payload(artifact_link),
      artifact_link
    )
  end

  @spec broadcast_artifact_link_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_artifact_link_updated(project_id, artifact_link) do
    broadcast_project(
      project_id,
      "artifact_link_updated",
      artifact_link_payload(artifact_link),
      artifact_link
    )
  end

  @spec broadcast_artifact_link_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_artifact_link_deleted(project_id, artifact_link) do
    broadcast_project(
      project_id,
      "artifact_link_deleted",
      artifact_link_payload(artifact_link),
      artifact_link
    )
  end

  @spec broadcast_chat_catalog_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_chat_catalog_created(project_id, entry),
    do: broadcast_chat_catalog(project_id, "chat_catalog_created", entry)

  @spec broadcast_chat_catalog_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_chat_catalog_updated(project_id, entry),
    do: broadcast_chat_catalog(project_id, "chat_catalog_updated", entry)

  @spec broadcast_chat_catalog_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_chat_catalog_deleted(project_id, entry),
    do: broadcast_chat_catalog(project_id, "chat_catalog_deleted", entry)

  @spec broadcast_chat_catalog_moved(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_chat_catalog_moved(project_id, entry) do
    payload =
      project_id
      |> chat_catalog_payload(entry)
      |> Map.put(:destination_project_id, entry.project_id)

    broadcast_project(project_id, "chat_catalog_moved", payload, entry)
  end

  defp broadcast_chat_catalog(project_id, event, entry),
    do: broadcast_project(project_id, event, chat_catalog_payload(project_id, entry), entry)

  defp chat_catalog_payload(project_id, entry) do
    %{
      schema_version: 1,
      project_id: project_id,
      installation_id: entry.installation_id,
      chat_id: entry.chat_id,
      status: to_string(entry.status),
      revision: entry.revision,
      updated_at: entry.updated_at,
      payload: ChatCatalogEntry.payload(entry)
    }
  end

  @spec broadcast_review_thread_created(String.t(), Sacrum.Repo.Schemas.ReviewThread.t()) ::
          :ok | {:error, term()}
  def broadcast_review_thread_created(project_id, thread),
    do: broadcast_review_thread(project_id, "review_thread_created", thread)

  @spec broadcast_review_thread_updated(String.t(), Sacrum.Repo.Schemas.ReviewThread.t()) ::
          :ok | {:error, term()}
  def broadcast_review_thread_updated(project_id, thread),
    do: broadcast_review_thread(project_id, "review_thread_updated", thread)

  @spec broadcast_review_thread_deleted(String.t(), Sacrum.Repo.Schemas.ReviewThread.t()) ::
          :ok | {:error, term()}
  def broadcast_review_thread_deleted(project_id, thread),
    do: broadcast_review_thread(project_id, "review_thread_deleted", thread)

  defp broadcast_review_thread(project_id, event, thread) do
    payload = thread |> ReviewThreadProjection.entry() |> version_payload()
    broadcast_project(project_id, event, payload, thread)
  end

  # Notification broadcasts

  @spec broadcast_notification_created(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_notification_created(project_id, notification) do
    broadcast_project(
      project_id,
      "notification_created",
      notification_payload(notification),
      notification
    )
  end

  @spec broadcast_notification_updated(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_notification_updated(project_id, notification) do
    broadcast_project(
      project_id,
      "notification_updated",
      notification_payload(notification),
      notification
    )
  end

  @spec broadcast_notification_deleted(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_notification_deleted(project_id, notification) do
    broadcast_project(
      project_id,
      "notification_deleted",
      notification_payload(notification),
      notification
    )
  end

  # Serialize once, preserving the project wire contract byte for byte. The
  # source is a trusted row (including a CDC delete before-image), never join
  # parameters. Legacy callers with payload-only maps still publish to projects.
  defp broadcast_project(project_id, event, payload, source) do
    result = SacrumWeb.Endpoint.broadcast("project:#{project_id}", event, payload)

    if is_binary(Map.get(source, :user_id)) do
      SacrumWeb.AccountChannel.broadcast_project_event(source.user_id, project_id, event, payload)
    end

    result
  end

  # Payload helpers

  defp version_payload(payload), do: Map.put(payload, :schema_version, @schema_version)

  defp task_payload(task) do
    version_payload(%{
      id: task.id,
      number: Map.get(task, :number),
      key: task_key(task),
      title: task.title,
      description: task.description,
      level: task.level,
      priority: task.priority,
      tags: task.tags,
      rejection_reason: task.rejection_reason,
      started_at: task.started_at,
      completed_at: task.completed_at,
      project_id: task.project_id,
      workflow_id: task.workflow_id,
      current_step_id: task.current_step_id,
      parent_id: task.parent_id,
      status: task.status,
      archived: task.archived,
      workspace: Task.workspace_payload(task),
      worktree: Task.legacy_worktree(task),
      run_controls: task_controls_payload(task),
      inserted_at: task.inserted_at,
      updated_at: task.updated_at
    })
  end

  defp task_key(%{project_id: project_id, number: number}) when is_integer(number) do
    query = from(p in Project, where: p.id == ^project_id, select: p.key_prefix)

    Project.task_key(Repo.one(query), number)
  end

  defp task_key(_task), do: nil

  defp task_updated_payload(task) do
    task
    |> task_payload()
    |> Map.put(:previous, Map.get(task, :previous, %{}))
  end

  defp task_deleted_payload(task) do
    version_payload(%{
      id: task.id,
      current_step_id: task.current_step_id,
      workflow_id: task.workflow_id,
      level: task.level,
      archived: task.archived
    })
  end

  defp task_parent_changed_payload(%{
         task_id: task_id,
         project_id: project_id,
         from_parent_id: from_parent_id,
         to_parent_id: to_parent_id,
         level: level
       }) do
    version_payload(%{
      task_id: task_id,
      project_id: project_id,
      from_parent_id: from_parent_id,
      to_parent_id: to_parent_id,
      level: level
    })
  end

  defp task_dependency_payload(dependency) do
    version_payload(%{
      id: dependency.id,
      task_id: dependency.task_id,
      depends_on_id: dependency.depends_on_id,
      project_id: dependency.project_id,
      depends_on_project_id: dependency.depends_on_project_id,
      inserted_at: dependency.inserted_at,
      updated_at: dependency.updated_at
    })
  end

  defp task_run_step_changed_payload(%{
         task_run_id: task_run_id,
         task_id: task_id,
         from_step_id: from_step_id,
         to_step_id: to_step_id,
         status: status,
         level: level
       }) do
    version_payload(%{
      task_run_id: task_run_id,
      task_id: task_id,
      from_step_id: from_step_id,
      to_step_id: to_step_id,
      status: TaskRunStatus.wire_value(status),
      level: level
    })
  end

  defp task_step_changed_payload(%{
         task_id: task_id,
         from_step_id: from_step_id,
         to_step_id: to_step_id,
         workflow_id: workflow_id,
         level: level
       }) do
    version_payload(%{
      task_id: task_id,
      from_step_id: from_step_id,
      to_step_id: to_step_id,
      workflow_id: workflow_id,
      level: level
    })
  end

  defp workflow_entity_payload(workflow) do
    version_payload(%{
      id: workflow.id,
      name: workflow.name,
      description: workflow.description,
      is_default: workflow.is_default,
      display_order: workflow.display_order,
      metadata: workflow.metadata,
      initial_step_id: workflow.initial_step_id,
      kanban_column: workflow.kanban_column,
      factory_name: workflow.factory_name,
      project_id: workflow.project_id,
      inserted_at: workflow.inserted_at,
      updated_at: workflow.updated_at
    })
  end

  defp step_payload(step) do
    version_payload(%{
      id: step.id,
      name: step.name,
      goal: step.goal,
      step_order: step.step_order,
      harness: step.harness,
      step_type: WorkflowStep.step_type_wire_value(step.step_type),
      config: step.config,
      persistence_options: step.persistence_options,
      verbose_daemon_logging: step.verbose_daemon_logging,
      workflow_id: step.workflow_id,
      project_id: step.project_id,
      inserted_at: step.inserted_at,
      updated_at: step.updated_at
    })
  end

  defp step_transition_payload(transition) do
    version_payload(%{
      id: transition.id,
      from_step_id: transition.from_step_id,
      to_step_id: transition.to_step_id,
      label: transition.label,
      session: transition.session,
      project_id: transition.project_id,
      inserted_at: transition.inserted_at,
      updated_at: transition.updated_at
    })
  end

  defp workflow_transition_payload(transition) do
    version_payload(%{
      id: transition.id,
      from_workflow_id: transition.from_workflow_id,
      to_workflow_id: transition.to_workflow_id,
      target_step_id: transition.target_step_id,
      label: transition.label,
      project_id: transition.project_id,
      inserted_at: transition.inserted_at,
      updated_at: transition.updated_at
    })
  end

  defp step_execution_payload(execution) do
    version_payload(%{
      id: field_value(execution, :id),
      task_id: field_value(execution, :task_id),
      task_run_id: field_value(execution, :task_run_id),
      workflow_id: field_value(execution, :workflow_id),
      step_id: field_value(execution, :step_id),
      project_id: field_value(execution, :project_id),
      step_name: field_value(execution, :step_name),
      step_type: WorkflowStep.step_type_wire_value(field_value(execution, :step_type)),
      status: field_value(execution, :status),
      context: field_value(execution, :context),
      config: field_value(execution, :config),
      output: field_value(execution, :output),
      transition_result: field_value(execution, :transition_result),
      model: field_value(execution, :model),
      model_provider: field_value(execution, :model_provider),
      harness: field_value(execution, :harness),
      input_tokens: field_value(execution, :input_tokens),
      output_tokens: field_value(execution, :output_tokens),
      session_input_tokens: field_value(execution, :session_input_tokens),
      session_cache_read_input_tokens: field_value(execution, :session_cache_read_input_tokens),
      session_output_tokens: field_value(execution, :session_output_tokens),
      session_total_tokens: field_value(execution, :session_total_tokens),
      context_window_input_tokens: field_value(execution, :context_window_input_tokens),
      context_window_cache_read_input_tokens:
        field_value(execution, :context_window_cache_read_input_tokens),
      context_window_total_tokens: field_value(execution, :context_window_total_tokens),
      cost: decimal_string(field_value(execution, :cost)),
      duration_ms: field_value(execution, :duration_ms),
      handoff: field_value(execution, :handoff),
      draft: field_value(execution, :draft),
      draft_updated_at: field_value(execution, :draft_updated_at),
      resume_session_id: field_value(execution, :resume_session_id),
      native_session_id: field_value(execution, :native_session_id),
      conversation_root_execution_id: field_value(execution, :conversation_root_execution_id),
      forked_from_execution_id: field_value(execution, :forked_from_execution_id),
      inserted_at: field_value(execution, :inserted_at),
      updated_at: field_value(execution, :updated_at)
    })
  end

  defp task_run_payload(task_run) do
    task_run
    |> task_run_base_payload()
    |> Map.put(:workspace, task_run_workspace(task_run))
    |> Map.put(:run_controls, task_run_controls_payload(task_run))
    |> version_payload()
  end

  defp task_run_workspace(task_run) do
    Task.workspace_payload(Repo.get(Task, task_run.task_id))
  end

  defp task_run_base_payload(nil), do: nil

  defp task_run_base_payload(task_run) do
    %{
      id: task_run.id,
      task_id: task_run.task_id,
      project_id: task_run.project_id,
      status: TaskRunStatus.wire_value(task_run.status),
      started_at: normalize_timestamp(task_run.started_at),
      ended_at: normalize_timestamp(task_run.ended_at),
      stop_requested_at: normalize_timestamp(task_run.stop_requested_at),
      latest_step_execution_id: task_run.latest_step_execution_id,
      outcome_kind: task_run.outcome_kind,
      outcome_context: task_run.outcome_context,
      parent_task_run_id: task_run.parent_task_run_id,
      root_task_run_id: task_run.root_task_run_id,
      triggered_by_step_execution_id: task_run.triggered_by_step_execution_id,
      inserted_at: normalize_timestamp(task_run.inserted_at),
      updated_at: normalize_timestamp(task_run.updated_at)
    }
  end

  defp task_run_controls_payload(task_run) do
    case RunControls.for_task_run(task_run) do
      {:ok, controls} ->
        run_controls_payload(controls)

      {:error, :not_found} ->
        nil
    end
  end

  defp task_controls_payload(%{user_id: user_id} = task) when is_binary(user_id) do
    case RunControls.for_task(user_id, task_struct(task)) do
      {:ok, controls} -> run_controls_payload(controls)
      {:error, :not_found} -> nil
    end
  end

  @dialyzer {:no_match, task_struct: 1}
  defp task_struct(%Task{} = task), do: task
  defp task_struct(task), do: struct(Task, task)

  defp run_controls_payload(controls) do
    controls
    |> RunControls.to_payload()
    |> Map.update!(:active_run, &task_run_base_payload/1)
  end

  # Ecto returns timestamps with six-digit microsecond precision while WalEx
  # preserves the precision present in the replication timestamp string.
  # Normalize both sources before comparing or broadcasting nested task runs.
  defp normalize_timestamp(%DateTime{microsecond: {microseconds, _precision}} = timestamp) do
    %{timestamp | microsecond: {microseconds, 6}}
  end

  defp normalize_timestamp(timestamp), do: timestamp

  defp session_log_payload(log) do
    version_payload(%{
      id: log.id,
      step_execution_id: log.step_execution_id,
      project_id: log.project_id,
      content: log.content,
      format: field_value(log, :format),
      logical_key: field_value(log, :logical_key),
      item_started_at: field_value(log, :item_started_at),
      inserted_at: log.inserted_at,
      updated_at: log.updated_at
    })
  end

  defp field_value(resource, field) when is_map(resource), do: Map.get(resource, field)
  defp decimal_string(nil), do: nil
  defp decimal_string(%Decimal{} = decimal), do: Decimal.to_string(decimal)
  defp decimal_string(value), do: value

  defp section_payload(section) do
    version_payload(%{
      id: section.id,
      task_id: section.task_id,
      project_id: section.project_id,
      section_type: section.section_type,
      content: section.content,
      section_order: section.section_order,
      done: section.done,
      done_at: section.done_at,
      inserted_at: section.inserted_at,
      updated_at: section.updated_at
    })
  end

  defp code_ref_payload(code_ref) do
    version_payload(%{
      id: code_ref.id,
      task_id: code_ref.task_id,
      section_id: code_ref.section_id,
      project_id: code_ref.project_id,
      path: code_ref.path,
      line_start: code_ref.line_start,
      line_end: code_ref.line_end,
      name: code_ref.name,
      description: code_ref.description,
      inserted_at: code_ref.inserted_at,
      updated_at: code_ref.updated_at
    })
  end

  defp artifact_payload(artifact) do
    version_payload(%{
      id: artifact.id,
      project_id: artifact.project_id,
      filename: artifact.filename,
      body: artifact.body,
      inserted_at: artifact.inserted_at,
      updated_at: artifact.updated_at
    })
  end

  defp notification_payload(notification) do
    version_payload(%{
      id: notification.id,
      project_id: notification.project_id,
      message: notification.message,
      severity: notification.severity,
      inserted_at: notification.inserted_at,
      read_at: notification.read_at
    })
  end

  defp artifact_link_payload(artifact_link) do
    version_payload(%{
      id: artifact_link.id,
      artifact_id: artifact_link.artifact_id,
      project_id: artifact_link.project_id,
      subject_type: artifact_link.subject_type,
      subject_id: artifact_link.subject_id,
      logical_name: artifact_link.logical_name,
      metadata: metadata_payload(artifact_link.metadata),
      inserted_at: artifact_link.inserted_at,
      updated_at: artifact_link.updated_at
    })
  end

  defp metadata_payload(nil), do: nil

  defp metadata_payload(%ArtifactLinkMetadata{} = metadata) do
    metadata_payload(Map.from_struct(metadata))
  end

  defp metadata_payload(metadata) when is_map(metadata) do
    %{
      "version" => metadata_value(metadata, :version),
      "content_kind" => metadata_value(metadata, :content_kind),
      "format" => metadata_value(metadata, :format),
      "origin" => metadata_value(metadata, :origin),
      "presentation" => metadata_value(metadata, :presentation),
      "extensions" => metadata_value(metadata, :extensions)
    }
  end

  defp metadata_value(metadata, key) do
    Map.get(metadata, key, Map.get(metadata, Atom.to_string(key)))
  end
end
