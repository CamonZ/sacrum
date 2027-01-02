defmodule Sacrum.Realtime.ProjectChannelCdcContract do
  @moduledoc """
  Canonical default-client ProjectChannel CDC contract.

  This module describes how committed Postgres changes are projected into the
  regular GUI/CLI event stream that `SacrumWeb.ProjectChannel` pushes to
  default clients. It is intentionally separate from daemon commands:
  `run_step` and `cancel_step` are worker instructions, not GUI state
  projections, and must not be implemented by the WalEx CDC projector.

  A stop boundary is represented by `TaskRun.status == :stopped`,
  `outcome_kind == "run_boundary"`, and the boundary step details in
  `outcome_context`. A later workflow invocation creates a new TaskRun and
  advances past that step before dispatching work; it does not resume the
  historical run.

  The contract is written in terms of logical change images:

  * `after_image_fields` are read from the committed row after insert/update.
  * `before_image_fields` are read from the row image before update/delete.
  * Derived events may join persisted rows that belong to the same project.

  Healthy live CDC is incremental only. Initial snapshots and reconnect/gap
  recovery are separate contracts exposed by this module so clients do not
  treat ordinary CDC events as invalidation/refetch hints.
  """

  @daemon_event_names ["run_step", "cancel_step"]

  @entity_projection :entity_projection
  @status_projection :status_projection
  @semantic_delta :semantic_delta
  @relation_change :relation_change

  @schema_version 1

  @task_payload_keys ~w(
    id number key title description level priority tags rejection_reason started_at completed_at project_id workflow_id
    current_step_id parent_id status archived workspace worktree inserted_at updated_at run_controls
  )a

  @task_source_image_fields [:user_id | @task_payload_keys -- [:key, :run_controls]]

  @task_event_payload_keys [:schema_version | @task_payload_keys]

  @task_bucket_identity_fields [:archived, :level, :current_step_id, :workflow_id]

  @task_updated_event_payload_keys [:previous | @task_event_payload_keys]

  @task_deleted_payload_keys ~w(
    schema_version id current_step_id workflow_id level archived
  )a

  @task_parent_changed_payload_keys ~w(
    schema_version task_id project_id from_parent_id to_parent_id level
  )a

  @task_dependency_payload_keys ~w(
    id task_id depends_on_id project_id depends_on_project_id inserted_at updated_at
  )a

  @task_dependency_event_payload_keys [:schema_version | @task_dependency_payload_keys]

  @workflow_payload_keys ~w(
    id name description is_default display_order metadata initial_step_id
    kanban_column factory_name project_id inserted_at updated_at
  )a

  @workflow_event_payload_keys [:schema_version | @workflow_payload_keys]

  @step_payload_keys ~w(
    id name goal step_order harness step_type config persistence_options verbose_daemon_logging workflow_id
    project_id inserted_at updated_at
  )a

  @step_event_payload_keys [:schema_version | @step_payload_keys]

  @step_transition_payload_keys ~w(
    id from_step_id to_step_id label session project_id inserted_at updated_at
  )a

  @step_transition_event_payload_keys [:schema_version | @step_transition_payload_keys]

  @workflow_transition_payload_keys ~w(
    id from_workflow_id to_workflow_id target_step_id label project_id inserted_at updated_at
  )a

  @workflow_transition_event_payload_keys [:schema_version | @workflow_transition_payload_keys]

  @step_execution_payload_keys ~w(
    id task_id task_run_id workflow_id step_id project_id step_name step_type status context config output
    transition_result model model_provider harness input_tokens output_tokens cost duration_ms handoff
    draft draft_updated_at session_input_tokens session_cache_read_input_tokens session_output_tokens session_total_tokens
    context_window_input_tokens context_window_cache_read_input_tokens context_window_total_tokens
    resume_session_id native_session_id conversation_root_execution_id forked_from_execution_id
    inserted_at updated_at
  )a

  @step_execution_event_payload_keys [:schema_version | @step_execution_payload_keys]

  @task_run_payload_keys ~w(
    schema_version id task_id project_id status started_at ended_at stop_requested_at
    latest_step_execution_id outcome_kind outcome_context parent_task_run_id root_task_run_id workspace
    triggered_by_step_execution_id inserted_at updated_at run_controls
  )a

  @task_run_base_payload_keys ~w(
    id task_id project_id status started_at ended_at stop_requested_at latest_step_execution_id
    outcome_kind outcome_context parent_task_run_id root_task_run_id
    triggered_by_step_execution_id inserted_at updated_at
  )a

  @task_run_controls_payload_keys ~w(
    runnable stoppable disabled_reason_code disabled_reason active_run
  )a

  @task_control_enrichment_source_changes [
    %{
      table: "task_runs",
      operation: [:insert, :update],
      after_image_fields: @task_run_base_payload_keys
    },
    %{
      table: "step_executions",
      operation: [:insert, :update],
      after_image_fields: [:id, :task_run_id, :status]
    },
    %{
      table: "task_dependencies",
      operation: [:insert, :update, :delete],
      before_image_fields: [:task_id, :depends_on_id, :project_id],
      after_image_fields: [:task_id, :depends_on_id, :project_id]
    }
  ]

  @task_run_control_source_changes [
    %{
      table: "tasks",
      operation: [:insert, :update],
      after_image_fields: [
        :id,
        :user_id,
        :project_id,
        :workflow_id,
        :current_step_id,
        :status,
        :completed_at,
        :archived
      ]
    },
    %{
      table: "step_executions",
      operation: [:insert, :update],
      after_image_fields: [:id, :task_run_id, :status]
    },
    %{
      table: "task_dependencies",
      operation: [:insert, :update, :delete],
      before_image_fields: [:task_id, :depends_on_id, :project_id],
      after_image_fields: [:task_id, :depends_on_id, :project_id]
    }
  ]

  @task_run_step_changed_payload_keys ~w(
    schema_version task_run_id task_id from_step_id to_step_id status level
  )a

  @task_step_changed_payload_keys ~w(
    schema_version task_id from_step_id to_step_id workflow_id level
  )a

  @session_log_payload_keys ~w(
    id step_execution_id project_id content format logical_key item_started_at inserted_at updated_at
  )a

  @session_log_event_payload_keys [:schema_version | @session_log_payload_keys]

  @section_payload_keys ~w(
    id task_id project_id section_type content section_order done done_at inserted_at updated_at
  )a

  @section_event_payload_keys [:schema_version | @section_payload_keys]

  @code_ref_payload_keys ~w(
    id task_id section_id project_id path line_start line_end name description order_index inserted_at updated_at
  )a

  @code_ref_event_payload_keys [:schema_version | @code_ref_payload_keys]

  @artifact_payload_keys ~w(
    id project_id filename body inserted_at updated_at
  )a

  @artifact_event_payload_keys [:schema_version | @artifact_payload_keys]

  @artifact_link_payload_keys ~w(
    id artifact_id project_id subject_type subject_id logical_name metadata inserted_at updated_at
  )a

  @artifact_link_event_payload_keys [:schema_version | @artifact_link_payload_keys]

  @notification_payload_keys ~w(
    id project_id message severity inserted_at read_at
  )a

  @notification_event_payload_keys [:schema_version | @notification_payload_keys]

  @contracts [
    %{
      event: "task_created",
      classification: @entity_projection,
      source_changes: [
        %{table: "tasks", operation: :insert, after_image_fields: @task_source_image_fields}
      ],
      payload_keys: @task_event_payload_keys,
      nested_payload_keys: %{
        run_controls: @task_run_controls_payload_keys,
        "run_controls.active_run": @task_run_base_payload_keys
      },
      schema_version: @schema_version,
      enrichment_source_changes: @task_control_enrichment_source_changes,
      derivation: %{
        run_controls:
          "post-commit server enrichment computed through Sacrum.TaskRuns.RunControls from the task after image, current active TaskRun, direct blockers, latest step execution, and TaskRegistry process state"
      },
      completeness:
        "Complete task row projection plus server-derived run controls for list/detail stores, hierarchy placement, workflow position, archive visibility, and compatibility status."
    },
    %{
      event: "task_updated",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "tasks",
          operation: :update,
          before_image_fields: @task_bucket_identity_fields,
          after_image_fields: @task_source_image_fields
        }
      ],
      payload_keys: @task_updated_event_payload_keys,
      nested_payload_keys: %{
        previous: @task_bucket_identity_fields,
        run_controls: @task_run_controls_payload_keys,
        "run_controls.active_run": @task_run_base_payload_keys
      },
      schema_version: @schema_version,
      enrichment_source_changes: @task_control_enrichment_source_changes,
      derivation: %{
        previous:
          "sparse before-image delta containing only changed fields among archived, level, current_step_id, and workflow_id; values come from the tasks before image and the map is empty when none changed",
        run_controls:
          "post-commit server enrichment computed through Sacrum.TaskRuns.RunControls from the task after image, current active TaskRun, direct blockers, latest step execution, and TaskRegistry process state"
      },
      completeness:
        "Complete task row projection plus sparse previous bucket identity and replacement run controls; clients can upsert the task, move pipeline counts, and update local control state without fetching the task."
    },
    %{
      event: "task_deleted",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "tasks",
          operation: :delete,
          before_image_fields: [
            :id,
            :project_id,
            :current_step_id,
            :workflow_id,
            :level,
            :archived
          ]
        }
      ],
      payload_keys: @task_deleted_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Deletion tombstone with before-image pipeline/archive fields so clients can remove the task and decrement any affected pipeline bucket without a task-position cache."
    },
    %{
      event: "task_parent_changed",
      classification: @semantic_delta,
      source_changes: [
        %{
          table: "tasks",
          operation: :update,
          before_image_fields: [:id, :parent_id],
          after_image_fields: [:id, :project_id, :parent_id, :level]
        }
      ],
      payload_keys: @task_parent_changed_payload_keys,
      schema_version: @schema_version,
      derivation: %{
        task_id: "tasks.id",
        from_parent_id: "tasks.parent_id before image",
        to_parent_id: "tasks.parent_id after image",
        project_id: "tasks.project_id after image",
        level: "tasks.level after image",
        emission_rule: "emit only when from_parent_id != to_parent_id"
      },
      completeness:
        "Semantic hierarchy delta for tree stores. It gives clients both old and new parent ids, while task_updated carries the complete replacement task row."
    },
    %{
      event: "task_dependency_created",
      classification: @relation_change,
      source_changes: [
        %{
          table: "task_dependencies",
          operation: :insert,
          after_image_fields: @task_dependency_payload_keys
        }
      ],
      payload_keys: @task_dependency_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete dependency edge projection for blocker/dependency views; clients add the edge without refetching. An edge between projects is sent to both project channels."
    },
    %{
      event: "task_dependency_deleted",
      classification: @relation_change,
      source_changes: [
        %{
          table: "task_dependencies",
          operation: :delete,
          before_image_fields: @task_dependency_payload_keys
        }
      ],
      payload_keys: @task_dependency_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete dependency edge tombstone from the before image so clients can remove by id or task/blocker endpoints without refetching."
    },
    %{
      event: "workflow_created",
      classification: @entity_projection,
      source_changes: [
        %{table: "workflows", operation: :insert, after_image_fields: @workflow_payload_keys}
      ],
      payload_keys: @workflow_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete workflow projection for workflow and pipeline graph stores."
    },
    %{
      event: "workflow_updated",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "workflows",
          operation: :update,
          before_image_fields: [:id],
          after_image_fields: @workflow_payload_keys
        }
      ],
      payload_keys: @workflow_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete workflow projection for in-place graph/list updates."
    },
    %{
      event: "workflow_deleted",
      classification: @entity_projection,
      source_changes: [
        %{table: "workflows", operation: :delete, before_image_fields: [:id, :project_id]}
      ],
      payload_keys: [:schema_version, :id],
      schema_version: @schema_version,
      completeness: "Deletion tombstone; clients remove the workflow by id."
    },
    %{
      event: "step_created",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "workflow_steps",
          operation: :insert,
          after_image_fields: @step_payload_keys
        }
      ],
      payload_keys: @step_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete workflow step projection, including the step_type-discriminated config needed by workflow editors."
    },
    %{
      event: "step_updated",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "workflow_steps",
          operation: :update,
          before_image_fields: [:id],
          after_image_fields: @step_payload_keys
        }
      ],
      payload_keys: @step_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete workflow step projection, including config, for in-place graph/editor updates."
    },
    %{
      event: "step_deleted",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "workflow_steps",
          operation: :delete,
          before_image_fields: [:id, :workflow_id, :project_id]
        }
      ],
      payload_keys: [:schema_version, :id, :workflow_id],
      schema_version: @schema_version,
      completeness:
        "Deletion tombstone with workflow scope so clients can remove the step from the correct graph."
    },
    %{
      event: "step_transition_created",
      classification: @relation_change,
      source_changes: [
        %{
          table: "step_transitions",
          operation: :insert,
          after_image_fields: @step_transition_payload_keys
        }
      ],
      payload_keys: @step_transition_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete step-edge projection for pipeline graph updates."
    },
    %{
      event: "step_transition_updated",
      classification: @relation_change,
      source_changes: [
        %{
          table: "step_transitions",
          operation: :update,
          after_image_fields: @step_transition_payload_keys
        }
      ],
      payload_keys: @step_transition_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete step-edge projection after an in-place label or session directive change."
    },
    %{
      event: "step_transition_deleted",
      classification: @relation_change,
      source_changes: [
        %{
          table: "step_transitions",
          operation: :delete,
          before_image_fields: @step_transition_payload_keys
        }
      ],
      payload_keys: @step_transition_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete relation tombstone from the before image, allowing clients to remove by id or endpoints without a step-transition cache."
    },
    %{
      event: "workflow_transition_created",
      classification: @relation_change,
      source_changes: [
        %{
          table: "workflow_transitions",
          operation: :insert,
          after_image_fields: @workflow_transition_payload_keys
        }
      ],
      payload_keys: @workflow_transition_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete workflow-edge projection for graph updates."
    },
    %{
      event: "workflow_transition_deleted",
      classification: @relation_change,
      source_changes: [
        %{
          table: "workflow_transitions",
          operation: :delete,
          before_image_fields: @workflow_transition_payload_keys
        }
      ],
      payload_keys: @workflow_transition_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete workflow-edge tombstone so clients can remove by id or by edge endpoints."
    },
    %{
      event: "step_execution_created",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "step_executions",
          operation: :insert,
          after_image_fields: @step_execution_payload_keys
        }
      ],
      payload_keys: @step_execution_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete attempt projection, including canonical route audit fields in context, transition_result, and handoff, for execution history and latest-attempt UI; not a pipeline movement signal."
    },
    %{
      event: "step_execution_status_changed",
      classification: @status_projection,
      source_changes: [
        %{
          table: "step_executions",
          operation: :update,
          before_image_fields: [:id, :status, :draft],
          after_image_fields: @step_execution_payload_keys
        }
      ],
      payload_keys: @step_execution_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete attempt status projection, including canonical route audit fields in context, transition_result, and handoff, and the human_input draft (also emitted when only the draft changes); clients update execution history without inferring TaskRun terminal state."
    },
    %{
      event: "task_run_created",
      classification: @entity_projection,
      source_changes: [
        %{table: "task_runs", operation: :insert, after_image_fields: @task_run_base_payload_keys}
        | @task_run_control_source_changes
      ],
      payload_keys: @task_run_payload_keys,
      nested_payload_keys: %{
        run_controls: @task_run_controls_payload_keys,
        "run_controls.active_run": @task_run_base_payload_keys
      },
      schema_version: @schema_version,
      derivation: %{
        run_controls:
          "server-side enrichment computed through Sacrum.TaskRuns.RunControls from the TaskRun after image, owning task row, direct blocker rows, latest step execution, and TaskRegistry process state; it is not a pure task_runs row projection"
      },
      completeness:
        "Complete run projection plus server-derived run controls for row controls and active-run state."
    },
    %{
      event: "task_run_updated",
      classification: @status_projection,
      source_changes: [
        %{
          table: "task_runs",
          operation: :update,
          before_image_fields: [:id, :status, :latest_step_execution_id],
          after_image_fields: @task_run_base_payload_keys
        }
        | @task_run_control_source_changes
      ],
      payload_keys: @task_run_payload_keys,
      nested_payload_keys: %{
        run_controls: @task_run_controls_payload_keys,
        "run_controls.active_run": @task_run_base_payload_keys
      },
      schema_version: @schema_version,
      derivation: %{
        run_controls:
          "server-side enrichment computed through Sacrum.TaskRuns.RunControls from the TaskRun after image, owning task row, direct blocker rows, latest step execution, and TaskRegistry process state; it is not a pure task_runs row projection"
      },
      completeness:
        "Complete run projection plus replacement run controls; clients must prefer this over local control recomputation."
    },
    %{
      event: "task_run_step_changed",
      classification: @semantic_delta,
      source_changes: [
        %{
          table: "tasks",
          operation: :update,
          before_image_fields: [:id, :current_step_id],
          after_image_fields: [:id, :project_id, :current_step_id, :level]
        },
        %{
          table: "task_runs",
          operation: [:insert, :update],
          before_image_fields: [:id, :status],
          after_image_fields: [:id, :task_id, :project_id, :status]
        }
      ],
      payload_keys: @task_run_step_changed_payload_keys,
      schema_version: @schema_version,
      derivation: %{
        task_run_id: "task_runs.id",
        task_id: "tasks.id",
        from_step_id:
          "tasks.current_step_id before image for movement; tasks.current_step_id after image for run-end events",
        to_step_id:
          "tasks.current_step_id after image for movement; nil when task_runs.status leaves active statuses at run end",
        status: "task_runs.status after image encoded with Sacrum.TaskRuns.Status.wire_value/1",
        level: "tasks.level after image",
        run_start_rule:
          "emit task_run_step_changed once immediately after task_run_created for each newly created root or child TaskRun, with from_step_id nil and to_step_id set to the task's current_step_id, before the first task_run_updated/dispatch event",
        run_boundary_rule:
          "a stop boundary emits the terminal stopped TaskRun projection with outcome_kind run_boundary; a later TaskRun emits its own creation and step-change projections after bypassing the boundary"
      },
      completeness:
        "Semantic movement delta for active pipeline buckets. It is derived from persisted task/task_run rows and carries all values needed to move counts."
    },
    %{
      event: "task_step_changed",
      classification: @semantic_delta,
      source_changes: [
        %{
          table: "tasks",
          operation: :update,
          before_image_fields: [:id, :current_step_id],
          after_image_fields: [:id, :project_id, :workflow_id, :current_step_id, :level]
        }
      ],
      payload_keys: @task_step_changed_payload_keys,
      schema_version: @schema_version,
      derivation: %{
        task_id: "tasks.id",
        from_step_id: "tasks.current_step_id before image",
        to_step_id: "tasks.current_step_id after image",
        workflow_id: "tasks.workflow_id after image",
        level: "tasks.level after image",
        emission_rule:
          "emit only when from_step_id != to_step_id and no active orchestrator/TaskRun owns the move"
      },
      completeness:
        "Semantic manual movement delta for pipeline buckets. No task_run_id/status is included because no TaskRun owns manual moves."
    },
    %{
      event: "session_log_created",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "session_logs",
          operation: :insert,
          after_image_fields: @session_log_payload_keys
        }
      ],
      payload_keys: @session_log_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete log projection keyed by step_execution_id; clients append this event. Session-log ingestion publishes it when an event is accepted, before the row is stored under the same id; session_logs is not in the CDC publication, so no committed-row copy follows. Streaming text deltas use the same payload and are never stored."
    },
    %{
      event: "section_created",
      classification: @entity_projection,
      source_changes: [
        %{table: "task_sections", operation: :insert, after_image_fields: @section_payload_keys}
      ],
      payload_keys: @section_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete section projection for task detail/checklist stores."
    },
    %{
      event: "section_updated",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "task_sections",
          operation: :update,
          before_image_fields: [:id],
          after_image_fields: @section_payload_keys
        }
      ],
      payload_keys: @section_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete section projection for task detail/checklist stores."
    },
    %{
      event: "section_deleted",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "task_sections",
          operation: :delete,
          before_image_fields: [:id, :task_id, :project_id]
        }
      ],
      payload_keys: [:schema_version, :id, :task_id],
      schema_version: @schema_version,
      completeness: "Deletion tombstone with task scope so clients can remove the section by id."
    },
    %{
      event: "code_ref_created",
      classification: @relation_change,
      source_changes: [
        %{table: "code_refs", operation: :insert, after_image_fields: @code_ref_payload_keys}
      ],
      payload_keys: @code_ref_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete code reference projection for task detail, section detail, and evidence views; clients add the reference without refetching."
    },
    %{
      event: "code_ref_updated",
      classification: @relation_change,
      source_changes: [
        %{
          table: "code_refs",
          operation: :update,
          before_image_fields: [:id],
          after_image_fields: @code_ref_payload_keys
        }
      ],
      payload_keys: @code_ref_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete code reference replacement for task detail, section detail, and evidence views."
    },
    %{
      event: "code_ref_deleted",
      classification: @relation_change,
      source_changes: [
        %{table: "code_refs", operation: :delete, before_image_fields: @code_ref_payload_keys}
      ],
      payload_keys: @code_ref_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete code reference tombstone from the before image so clients can remove by id without refetching."
    },
    %{
      event: "artifact_created",
      classification: @entity_projection,
      source_changes: [
        %{table: "artifacts", operation: :insert, after_image_fields: @artifact_payload_keys}
      ],
      payload_keys: @artifact_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete artifact file projection for incremental file-content updates."
    },
    %{
      event: "artifact_updated",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "artifacts",
          operation: :update,
          before_image_fields: [:id, :project_id],
          after_image_fields: @artifact_payload_keys
        }
      ],
      payload_keys: @artifact_event_payload_keys,
      schema_version: @schema_version,
      completeness: "Complete artifact file replacement for incremental filename or body updates."
    },
    %{
      event: "artifact_deleted",
      classification: @entity_projection,
      source_changes: [
        %{table: "artifacts", operation: :delete, before_image_fields: @artifact_payload_keys}
      ],
      payload_keys: @artifact_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete artifact tombstone from the before image so clients can remove the file without refetching."
    },
    %{
      event: "artifact_link_created",
      classification: @relation_change,
      source_changes: [
        %{
          table: "artifact_links",
          operation: :insert,
          after_image_fields: @artifact_link_payload_keys
        }
      ],
      payload_keys: @artifact_link_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete attachment projection with subject identity, logical name, and JSON metadata envelope."
    },
    %{
      event: "artifact_link_updated",
      classification: @relation_change,
      source_changes: [
        %{
          table: "artifact_links",
          operation: :update,
          before_image_fields: [:id, :project_id],
          after_image_fields: @artifact_link_payload_keys
        }
      ],
      payload_keys: @artifact_link_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete attachment replacement for incremental logical-name or metadata updates."
    },
    %{
      event: "artifact_link_deleted",
      classification: @relation_change,
      source_changes: [
        %{
          table: "artifact_links",
          operation: :delete,
          before_image_fields: @artifact_link_payload_keys
        }
      ],
      payload_keys: @artifact_link_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete attachment tombstone from the before image, including cascade deletes, so clients can remove stale attachments."
    },
    %{
      event: "notification_created",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "notifications",
          operation: :insert,
          after_image_fields: @notification_payload_keys
        }
      ],
      payload_keys: @notification_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete notification with the daemon-authored Markdown message stored intact; clients deduplicate by id against projectNotifications history."
    },
    %{
      event: "notification_updated",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "notifications",
          operation: :update,
          before_image_fields: [:id, :project_id],
          after_image_fields: @notification_payload_keys
        }
      ],
      payload_keys: @notification_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete notification replacement when it is marked read; clients replace by id and apply read_at."
    },
    %{
      event: "notification_deleted",
      classification: @entity_projection,
      source_changes: [
        %{
          table: "notifications",
          operation: :delete,
          before_image_fields: @notification_payload_keys
        }
      ],
      payload_keys: @notification_event_payload_keys,
      schema_version: @schema_version,
      completeness:
        "Complete notification tombstone from the before image, including cascades from project and account deletion."
    }
  ]

  @initial_snapshot_contract %{
    purpose: "Build a complete GUI store before applying live CDC events.",
    mode: :snapshot_then_stream,
    required_scope: [:project_id, :user_id],
    cursor_rule:
      "Capture a CDC cursor/LSN for the snapshot boundary, read all project rows at or before that boundary, then apply committed WalEx changes after that cursor in commit order.",
    source_tables: ~w(
      projects workflows workflow_steps step_transitions workflow_transitions tasks task_runs
      step_executions session_logs task_sections task_dependencies code_refs artifacts artifact_links
      notifications chat_catalog_entries review_threads
    ),
    gui_projection:
      "Equivalent to the GraphQL task list/detail, pipeline summary, run trace, and section queries for the project. Include archived tasks when building a full local store."
  }

  @reconnect_gap_recovery_contract %{
    healthy_reconnect:
      "If the client's last acknowledged CDC cursor is still retained, replay changes after that cursor in commit order and de-duplicate by event name plus primary key/update timestamp where needed.",
    gap_detected:
      "If the cursor is missing, out of retention, or sequence continuity is uncertain, discard speculative incremental counts, rerun the initial snapshot contract, and resume from the new snapshot cursor.",
    client_rule:
      "Routine live CDC events are projections, not invalidation signals. Refetch is reserved for initial load and explicit gap recovery."
  }

  @chat_catalog_keys ~w(schema_version project_id installation_id chat_id status revision payload updated_at)a
  @chat_catalog_row_fields ~w(
    id user_id project_id installation_id chat_id status revision metadata classifications task_id
    parent_chat_id review_thread_id gate_execution_id gate_task_run_id deleted updated_at
  )a
  @contracts @contracts ++
               Enum.map(
                 [
                   {"chat_catalog_created", :insert},
                   {"chat_catalog_updated", :update},
                   {"chat_catalog_deleted", :delete}
                 ],
                 fn {event, operation} ->
                   %{
                     event: event,
                     classification: @entity_projection,
                     source_changes: [
                       Map.put(
                         %{table: "chat_catalog_entries", operation: operation},
                         if(operation == :delete,
                           do: :before_image_fields,
                           else: :after_image_fields
                         ),
                         @chat_catalog_row_fields
                       )
                     ],
                     payload_keys: @chat_catalog_keys,
                     schema_version: @schema_version,
                     completeness:
                       "Complete machine-scoped catalog replacement; apply only to matching installation and project, monotonically by revision."
                   }
                 end
               )
  @contracts [
    %{
      event: "chat_catalog_moved",
      classification: @relation_change,
      source_changes: [
        %{
          table: "chat_catalog_entries",
          operation: :update,
          before_image_fields: ~w(id project_id)a,
          after_image_fields: @chat_catalog_row_fields
        }
      ],
      payload_keys: [:destination_project_id | @chat_catalog_keys],
      schema_version: @schema_version,
      completeness:
        "Sent to the project the chat left. Remove the chat from project_id without deleting its transcript or local sidecars; destination_project_id receives the complete replacement as chat_catalog_updated at the same revision."
    }
    | @contracts
  ]

  @review_thread_row_fields ~w(
    id user_id project_id installation_id revision updated_at parent_chat_id path side home_kind
    tool_use_id original_commit_id original_blob_id original_start_line original_line
    start_line line status outdated_noted origin_kind origin_ref links deleted
  )a
  @review_thread_sources %{
    insert: %{
      table: "review_threads",
      operation: :insert,
      after_image_fields: @review_thread_row_fields
    },
    update: %{
      table: "review_threads",
      operation: :update,
      after_image_fields: @review_thread_row_fields
    },
    delete: %{
      table: "review_threads",
      operation: :delete,
      before_image_fields: @review_thread_row_fields
    }
  }
  @contracts @contracts ++
               Enum.map(
                 [
                   {"review_thread_created", [:insert],
                    "Complete replacement for a live thread insert."},
                   {"review_thread_updated", [:update],
                    "Complete replacement for a live thread update."},
                   {"review_thread_deleted", [:insert, :update, :delete],
                    "Complete tombstone for a soft deletion, or the last row image for a physical deletion. Apply review_thread_deleted as a removal at the same or a newer revision, regardless of payload.deleted."}
                 ],
                 fn {event, operations, completeness} ->
                   %{
                     event: event,
                     classification: @entity_projection,
                     source_changes:
                       Enum.map(operations, &Map.fetch!(@review_thread_sources, &1)),
                     payload_keys:
                       ~w(schema_version project_id installation_id thread_id revision updated_at payload)a,
                     schema_version: @schema_version,
                     completeness: completeness
                   }
                 end
               )
  @event_names Enum.map(@contracts, & &1.event)

  @spec daemon_event_names() :: [String.t()]
  def daemon_event_names, do: @daemon_event_names

  @spec regular_event_names() :: [String.t()]
  def regular_event_names, do: @event_names

  @spec intercepted_event_names() :: [String.t()]
  def intercepted_event_names, do: @event_names ++ @daemon_event_names

  @spec contracts() :: [map()]
  def contracts, do: @contracts

  @spec contract_for(String.t()) :: {:ok, map()} | {:error, :daemon_event | :unknown_event}
  def contract_for(event) when event in @daemon_event_names, do: {:error, :daemon_event}

  def contract_for(event) when is_binary(event) do
    case Enum.find(@contracts, &(&1.event == event)) do
      nil -> {:error, :unknown_event}
      contract -> {:ok, contract}
    end
  end

  @spec regular_event?(String.t()) :: boolean()
  def regular_event?(event), do: event in @event_names

  @spec daemon_event?(String.t()) :: boolean()
  def daemon_event?(event), do: event in @daemon_event_names

  @spec initial_snapshot_contract() :: map()
  def initial_snapshot_contract, do: @initial_snapshot_contract

  @spec reconnect_gap_recovery_contract() :: map()
  def reconnect_gap_recovery_contract, do: @reconnect_gap_recovery_contract
end
