defmodule SacrumWeb.Graphql.Types.ExecutionTypes do
  @moduledoc """
  GraphQL type definitions for StepExecution and SessionLog resources.
  """

  use Absinthe.Schema.Notation

  require Logger

  import Absinthe.Resolution.Helpers

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.Routing.HumanInput.Draft
  alias Sacrum.Orchestrator.{Scheduler, TaskRunPlacement}
  alias Sacrum.Realtime.CommandBroadcaster
  alias Sacrum.Repo.Schemas.BlockingStep
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.Repo.Schemas.WorkflowStep
  alias Sacrum.Repo.Schemas.WorkflowStep.Config.HumanInput, as: HumanInputConfig
  alias Sacrum.TaskRuns.AdmissionReason
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus
  alias SacrumWeb.Graphql.{ChangesetErrors, HistoryErrors}
  alias SacrumWeb.Graphql.Types.AdmissionTypes

  object :task_run do
    field :id, :id
    field :task_id, :id
    field :project_id, :id
    field :user_id, :id

    field :max_concurrency, :integer do
      resolve(fn task_run, _args, _resolution ->
        case Accounts.TaskRuns.get_concurrency_scope(task_run) do
          {:ok, %{max_concurrency: max_concurrency}} -> {:ok, max_concurrency}
          {:error, :not_found} -> {:ok, nil}
        end
      end)
    end

    field :status, :string do
      resolve(fn task_run, _args, _resolution ->
        {:ok, TaskRunStatus.wire_value(task_run.status)}
      end)
    end

    field :started_at, :datetime
    field :ended_at, :datetime
    field :stop_requested_at, :datetime
    field :latest_step_execution_id, :id
    field :outcome_kind, :string
    field :outcome_context, :json
    field :parent_task_run_id, :id
    field :root_task_run_id, :id
    field :triggered_by_step_execution_id, :id
    field :inserted_at, :datetime
    field :updated_at, :datetime

    field :actual_location_id, :uuid4
    field :actual_daemon_id, :uuid4
    field :admission_diagnosis, :admission_diagnosis, resolve: &AdmissionTypes.diagnosis/3

    field :artifact_links, non_null(list_of(non_null(:run_artifact_link))) do
      resolve(fn run, _, %{context: %{current_user: user}} ->
        batch({Accounts.Artifacts, :run_links, user.id}, run.id, fn links ->
          {:ok, Map.get(links, run.id, [])}
        end)
      end)
    end

    field :workspace, :task_workspace do
      resolve(fn task_run, _args, %{context: %{current_user: user}} ->
        case Accounts.Tasks.find(user.id, task_run.task_id) do
          {:ok, task} -> {:ok, Task.workspace_payload(task)}
          {:error, :not_found} -> {:ok, nil}
        end
      end)
    end

    field :task, :task do
      resolve(dataloader(Accounts.Tasks))
    end

    field :project, :project do
      resolve(dataloader(Accounts.Projects))
    end

    field :latest_step_execution, :step_execution do
      resolve(dataloader(Accounts.StepExecutions))
    end

    field :parent_task_run, :task_run do
      resolve(dataloader(Accounts.TaskRuns))
    end

    field :root_task_run, :task_run do
      resolve(dataloader(Accounts.TaskRuns))
    end

    field :triggered_by_step_execution, :step_execution do
      resolve(dataloader(Accounts.StepExecutions))
    end

    field :child_task_runs, list_of(:task_run) do
      resolve(dataloader(Accounts.TaskRuns))
    end

    field :step_executions, list_of(:step_execution) do
      resolve(dataloader(Accounts.StepExecutions))
    end
  end

  object :step_execution do
    field :id, :id
    field :task_id, :id
    field :task_run_id, :id
    field :step_id, :id
    field :step_name, :string

    field :step_type, :string do
      resolve(fn execution, _args, _resolution ->
        {:ok, WorkflowStep.step_type_wire_value(execution.step_type)}
      end)
    end

    field :status, :string
    field :context, :json

    field :config, :workflow_step_config do
      description(
        "The step config as this execution used it, with templates rendered; null for stop and finish executions."
      )
    end

    field :output, :string
    field :transition_result, :string
    field :model, :string
    field :model_provider, :string
    field :harness, :string
    field :input_tokens, :integer
    field :output_tokens, :integer
    field :session_input_tokens, :integer
    field :session_cache_read_input_tokens, :integer
    field :session_output_tokens, :integer
    field :session_total_tokens, :integer
    field :context_window_input_tokens, :integer
    field :context_window_cache_read_input_tokens, :integer
    field :context_window_total_tokens, :integer
    field :cost, :decimal
    field :duration_ms, :integer
    field :handoff, :json

    field :draft, :human_input_draft do
      description(
        "The response being built on a draftable human_input execution; null for other executions."
      )

      resolve(fn execution, _args, _resolution ->
        if HumanInputConfig.draftable?(execution.config) do
          {:ok, Draft.view(execution)}
        else
          {:ok, nil}
        end
      end)
    end

    field :resume_session_id, :string do
      description("Native conversation id this execution was dispatched to resume or fork.")
    end

    field :native_session_id, :string do
      description("Native conversation id the daemon reported for this execution.")
    end

    field :conversation_root_execution_id, :id do
      description(
        "Execution that started this execution's conversation: itself for new and forked " <>
          "conversations, the source's root when resumed. Null for steps without a conversation."
      )
    end

    field :forked_from_execution_id, :id do
      description("Execution whose conversation this execution forked, when forked.")
    end

    field :inserted_at, :datetime
    field :updated_at, :datetime

    # Associations
    field :workflow_id, :id

    field :workflow, :workflow do
      resolve(dataloader(Accounts.Workflows))
    end

    field :task_run, :task_run do
      resolve(dataloader(Accounts.TaskRuns))
    end

    field :project_id, :id

    field :project, :project do
      resolve(dataloader(Accounts.Projects))
    end

    field :session_logs, list_of(:session_log) do
      resolve(fn execution, _args, %{context: %{current_user: user}} ->
        if Ecto.assoc_loaded?(execution.session_logs) do
          {:ok, execution.session_logs}
        else
          batch(
            {Accounts.SessionLogs, :batch_for_step_executions, user.id},
            execution.id,
            fn batch_results ->
              case Map.get(batch_results, execution.id, {:ok, []}) do
                {:ok, logs} -> {:ok, logs}
                {:error, :history_read_limit_exceeded} -> legacy_read_limit_error(:session_logs)
              end
            end
          )
        end
      end)
    end
  end

  object :session_log do
    field :id, :id
    field :content, :string
    field :format, :string
    field :logical_key, :string
    field :item_started_at, :datetime
    field :inserted_at, :datetime
    field :updated_at, :datetime

    # Associations
    field :step_execution_id, :id

    field :step_execution, :step_execution do
      resolve(dataloader(Accounts.StepExecutions))
    end

    field :project_id, :id

    field :project, :project do
      resolve(dataloader(Accounts.Projects))
    end
  end

  object :task_run_trace do
    field :root_task_run_id, :id
    field :task_runs, list_of(:task_run)
    field :step_executions, list_of(:step_execution)
    field :session_logs, list_of(:session_log)
  end

  object :task_run_log_history_execution do
    description(
      "Scalar step execution context for bounded run log history; never fetches associations."
    )

    field :id, non_null(:id)
    field :task_id, non_null(:id)
    field :task_run_id, non_null(:id)
    field :workflow_id, :id
    field :step_id, :id
    field :step_name, non_null(:string)

    field :step_type, non_null(:string) do
      resolve(fn execution, _args, _resolution ->
        {:ok, WorkflowStep.step_type_wire_value(execution.step_type)}
      end)
    end

    field :status, :string
    field :model, :string
    field :model_provider, :string
    field :harness, :string
    field :duration_ms, :integer
    field :conversation_root_execution_id, :id
    field :forked_from_execution_id, :id

    field :attempt, non_null(:integer) do
      description("1 for a new visit to the step, increasing with each retry of a failure.")
    end

    field :retry_of_execution_id, :id
    field :has_logs, non_null(:boolean)
    field :inserted_at, non_null(:datetime)
    field :updated_at, non_null(:datetime)
  end

  object :task_run_log_history_log do
    description(
      "Scalar session log entry for bounded run log history; never fetches associations."
    )

    field :id, non_null(:id)
    field :step_execution_id, non_null(:id)
    field :project_id, non_null(:id)
    field :content, :string
    field :content_bytes, non_null(:integer)
    field :oversized, non_null(:boolean)
    field :format, non_null(:string)
    field :logical_key, :string
    field :item_started_at, :datetime
    field :inserted_at, non_null(:datetime)
    field :updated_at, non_null(:datetime)
  end

  object :task_run_execution_index_page do
    field :task_run, non_null(:task_run_history_run)
    field :entries, non_null(list_of(non_null(:task_run_log_history_execution)))
    field :has_more, non_null(:boolean)
    field :next_cursor, :string
  end

  object :step_execution_log_history_page do
    field :task_run, non_null(:task_run_history_run)
    field :step_execution, non_null(:task_run_log_history_execution)
    field :entries, non_null(list_of(non_null(:task_run_log_history_log)))
    field :has_more, non_null(:boolean)
    field :next_cursor, :string
  end

  object :task_run_log_history_entry do
    field :session_log, non_null(:task_run_log_history_log)
    field :step_execution, non_null(:task_run_log_history_execution)
  end

  object :task_run_log_history_page do
    field :task_run, non_null(:task_run_history_run)
    field :entries, non_null(list_of(non_null(:task_run_log_history_entry)))

    field :has_more, non_null(:boolean) do
      description("True when older logs exist before the last returned entry.")
    end

    field :next_cursor, :string do
      description(
        "Opaque cursor to pass as beforeCursor for the next older page; null when hasMore is false."
      )
    end
  end

  object :run_artifact_link do
    field :id, non_null(:id)
    field :artifact_id, non_null(:id)
    field :subject_id, non_null(:id)
    field :subject_type, non_null(:string)
    field :logical_name, :string
  end

  object :run_placement_request do
    field :pinned_location_id, :uuid4
    field :placement_requirements, list_of(non_null(:string))
  end

  object :task_run_history_task do
    description("The task fields the run-history sidebar needs to label and group a run.")

    field :id, :id
    field :title, :string
    field :level, :string
    field :parent_id, :id
    field :workflow_id, :id
    field :workflow_name, :string
    field :completed_at, :datetime
  end

  object :task_run_history_run do
    description("Scalar run snapshot for project history; fields never fetch associations.")
    field :actual_location_id, :uuid4
    field :actual_daemon_id, :uuid4
    field :admission_diagnosis, :admission_diagnosis, resolve: &AdmissionTypes.diagnosis/3
    field :id, :id
    field :task_id, :id
    field :project_id, :id

    field :status, :string do
      resolve(fn run, _, _ -> {:ok, TaskRunStatus.wire_value(run.status)} end)
    end

    field :started_at, :datetime
    field :ended_at, :datetime
    field :stop_requested_at, :datetime
    field :latest_step_execution_id, :id
    field :outcome_kind, :string
    field :outcome_context, :json
    field :parent_task_run_id, :id
    field :root_task_run_id, :id
    field :triggered_by_step_execution_id, :id
    field :inserted_at, :datetime
    field :updated_at, :datetime
  end

  object :task_run_history_entry do
    field :request, :run_placement_request
    field :checkout, :project_location
    field :task_run, :task_run_history_run
    field :task, :task_run_history_task
  end

  object :task_run_history_page do
    field :entries, list_of(:task_run_history_entry)

    field :has_more, :boolean do
      description("True when more entries follow the last returned one.")
    end

    field :hidden_completed_count, :integer do
      description(
        "Matching finished runs of open tasks hidden by the completed filter; zero when completed history is included."
      )
    end
  end

  object :task_subtree_run_target do
    field :task_id, non_null(:id)
    field :task_run_id, non_null(:id)
  end

  object :task_subtree_execution_summary do
    field :total_runs, non_null(:integer)
    field :total_executions, non_null(:integer)
    field :latest_run, :task_subtree_run_target
  end

  object :execution_queries do
    field :active_run, :task_run do
      arg(:task_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id}, %{context: %{current_user: user}} ->
        with {:ok, _task} <- Accounts.Tasks.find(user.id, task_id) do
          case Accounts.TaskRuns.get_active_for_task(user.id, task_id) do
            {:ok, task_run} -> {:ok, task_run}
            {:error, :not_found} -> {:ok, nil}
          end
        end
      end)
    end

    field :active_runs, list_of(:task_run) do
      arg(:project_id, non_null(:uuid4))

      resolve(fn %{project_id: project_id}, %{context: %{current_user: user}} ->
        with {:ok, _project} <- Accounts.Projects.get_by(user.id, conditions: [id: project_id]) do
          {:ok, Accounts.TaskRuns.list_active_for_project(user.id, project_id)}
        end
      end)
    end

    field :task_runs, list_of(:task_run) do
      arg(:task_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id}, %{context: %{current_user: user}} ->
        with {:ok, _task} <- Accounts.Tasks.find(user.id, task_id) do
          {:ok, Accounts.TaskRuns.list_by(user.id, conditions: [task_id: task_id])}
        end
      end)
    end

    field :task_subtree_execution_summary, :task_subtree_execution_summary do
      arg(:task_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id}, %{context: %{current_user: user}} ->
        Accounts.TaskRuns.subtree_execution_summary(user.id, task_id)
      end)
    end

    @desc """
    Project run history ordered by updatedAt, then id, descending. Pass the
    updatedAt and id of the last entry already held to resume after it. Runs
    of archived tasks are not history. Without
    includeCompleted, runs of completed tasks and runs that finished completed
    or stopped are skipped. search matches a run or task id prefix or a task
    title substring, case-insensitively.
    """
    field :project_run_history, :task_run_history_page do
      arg(:project_id, non_null(:uuid4))
      arg(:after_updated_at, :datetime)
      arg(:after_id, :uuid4)
      arg(:limit, :integer)
      arg(:include_completed, :boolean, default_value: false)
      arg(:search, :string)

      resolve(fn %{project_id: project_id} = args, %{context: %{current_user: user}} ->
        with {:ok, cursor} <- history_cursor(args) do
          user.id
          |> Accounts.TaskRuns.list_history_for_project(project_id,
            cursor: cursor,
            limit: Map.get(args, :limit),
            include_completed: args.include_completed,
            search: Map.get(args, :search)
          )
          |> history_result()
        end
      end)
    end

    field :task_run, :task_run do
      arg(:id, non_null(:uuid4))

      resolve(fn %{id: id}, %{context: %{current_user: user}} ->
        Accounts.TaskRuns.get_by(user.id, conditions: [id: id])
      end)
    end

    @desc """
    Resolve a task's selected TaskRun, or its active run, or its most recent
    run without loading full run history. Returns null when the task has no runs.
    """
    field :resolve_task_run, :task_run_history_run do
      arg(:task_id, non_null(:uuid4))
      arg(:task_run_id, :uuid4)

      resolve(fn %{task_id: task_id} = args, %{context: %{current_user: user}} ->
        Accounts.TaskRuns.resolve_for_task(user.id, task_id, Map.get(args, :task_run_id))
      end)
    end

    @desc """
    Lightweight newest-first index of step executions for a single TaskRun,
    independent of whether an execution has logs. Excludes full prompts,
    contexts, outputs, and logs.
    """
    field :task_run_executions, :task_run_execution_index_page do
      arg(:task_run_id, non_null(:uuid4))
      arg(:before_cursor, :string)
      arg(:limit, :integer)

      resolve(fn %{task_run_id: task_run_id} = args, %{context: %{current_user: user}} ->
        user.id
        |> Accounts.TaskRuns.list_execution_index_for_run(task_run_id,
          cursor: Map.get(args, :before_cursor),
          limit: Map.get(args, :limit)
        )
        |> HistoryErrors.translate()
      end)
    end

    @desc "Direct scalar metadata lookup for one step execution within a TaskRun."
    field :task_run_execution, :task_run_log_history_execution do
      arg(:task_run_id, non_null(:uuid4))
      arg(:step_execution_id, non_null(:uuid4))

      resolve(fn %{task_run_id: task_run_id, step_execution_id: step_execution_id},
                 %{context: %{current_user: user}} ->
        Accounts.TaskRuns.get_execution_summary_for_run(user.id, task_run_id, step_execution_id)
      end)
    end

    @desc """
    Bounded newest-first session log history for a single step execution within
    a TaskRun. Returns execution metadata even when the execution has no logs.
    """
    field :step_execution_log_history, :step_execution_log_history_page do
      arg(:task_run_id, non_null(:uuid4))
      arg(:step_execution_id, non_null(:uuid4))
      arg(:before_cursor, :string)
      arg(:limit, :integer)

      resolve(fn %{task_run_id: task_run_id, step_execution_id: step_execution_id} = args,
                 %{context: %{current_user: user}} ->
        user.id
        |> Accounts.TaskRuns.list_log_history_for_execution(task_run_id, step_execution_id,
          cursor: Map.get(args, :before_cursor),
          limit: Map.get(args, :limit)
        )
        |> HistoryErrors.translate()
      end)
    end

    @desc """
    Bounded newest-first session log history for a single TaskRun across all
    of its step executions. Pass nextCursor as beforeCursor to fetch older
    entries. Enforces server row and byte budgets without silent truncation.
    """
    field :task_run_log_history, :task_run_log_history_page do
      arg(:task_run_id, non_null(:uuid4))
      arg(:before_cursor, :string)
      arg(:limit, :integer)

      resolve(fn %{task_run_id: task_run_id} = args, %{context: %{current_user: user}} ->
        user.id
        |> Accounts.TaskRuns.list_log_history_for_run(task_run_id,
          cursor: Map.get(args, :before_cursor),
          limit: Map.get(args, :limit)
        )
        |> HistoryErrors.translate()
      end)
    end

    field :task_run_trace, :task_run_trace do
      arg(:root_task_run_id, non_null(:uuid4))

      resolve(fn %{root_task_run_id: root_task_run_id},
                 %{context: %{current_user: user}} = resolution ->
        opts = trace_projection_opts(resolution)

        case Accounts.TaskRuns.get_trace(user.id, root_task_run_id, opts) do
          {:ok, trace} -> {:ok, trace}
          {:error, :history_read_limit_exceeded} -> legacy_read_limit_error(:task_run_trace)
          {:error, reason} -> {:error, reason}
        end
      end)
    end

    field :step_executions, list_of(:step_execution) do
      arg(:task_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id}, %{context: %{current_user: user}} ->
        with {:ok, _task} <- Accounts.Tasks.find(user.id, task_id) do
          executions = Accounts.StepExecutions.list_by(user.id, conditions: [task_id: task_id])
          {:ok, executions}
        end
      end)
    end

    field :step_execution, :step_execution do
      arg(:id, non_null(:uuid4))

      resolve(fn %{id: id}, %{context: %{current_user: user}} ->
        case Accounts.StepExecutions.get_by(user.id, conditions: [id: id]) do
          {:ok, execution} -> {:ok, execution}
          error -> error
        end
      end)
    end

    field :session_logs, list_of(:session_log) do
      arg(:step_execution_id, non_null(:uuid4))

      resolve(fn %{step_execution_id: exec_id}, %{context: %{current_user: user}} ->
        case Accounts.SessionLogs.list_for_step_execution(user.id, exec_id) do
          {:ok, logs} -> {:ok, logs}
          {:error, :history_read_limit_exceeded} -> legacy_read_limit_error(:session_logs)
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  object :execution_mutations do
    field :run_workflow, :task_run do
      arg(:task_id, non_null(:uuid4))
      arg(:max_concurrency, :integer)

      resolve(fn %{task_id: task_id} = args, %{context: %{current_user: user}} ->
        with {:ok, _task} <-
               schedule_task_for_mutation(
                 :run_workflow,
                 task_id,
                 user,
                 Map.take(args, [:max_concurrency])
               ) do
          Accounts.TaskRuns.get_active_for_task(user.id, task_id)
        end
      end)
    end

    field :stop_run, :task_run do
      arg(:task_id, :uuid4)
      arg(:task_run_id, :uuid4)

      resolve(fn args, %{context: %{current_user: user}} ->
        stop_run(args, user)
      end)
    end

    field :update_step_execution, :step_execution do
      arg(:id, non_null(:uuid4))
      arg(:step_name, :string)
      arg(:status, :string)
      arg(:context, :json)
      arg(:output, :string)
      arg(:transition_result, :string)
      arg(:model, :string)
      arg(:model_provider, :string)
      arg(:harness, :string)
      arg(:input_tokens, :integer)
      arg(:output_tokens, :integer)
      arg(:session_input_tokens, :integer)
      arg(:session_cache_read_input_tokens, :integer)
      arg(:session_output_tokens, :integer)
      arg(:session_total_tokens, :integer)
      arg(:context_window_input_tokens, :integer)
      arg(:context_window_cache_read_input_tokens, :integer)
      arg(:context_window_total_tokens, :integer)
      arg(:cost, :decimal)
      arg(:duration_ms, :integer)
      arg(:native_session_id, :string)

      resolve(fn %{id: id} = args, %{context: %{current_user: user}} ->
        Logger.info(
          "[updateStepExecution] Mutation called: exec=#{id} attrs=#{inspect(Map.keys(Map.drop(args, [:id])))}"
        )

        with {:ok, execution} <- Accounts.StepExecutions.get_by(user.id, conditions: [id: id]) do
          attrs = Map.drop(args, [:id])

          Logger.info(
            "[updateStepExecution] Found execution: status=#{execution.status}, updating with #{inspect(attrs)}"
          )

          case Accounts.StepExecutions.update(execution, attrs) do
            {:error, %Ecto.Changeset{} = changeset} ->
              {:error, ChangesetErrors.format(changeset)}

            result ->
              result
          end
        end
      end)
    end

    field :create_session_log, :session_log do
      arg(:step_execution_id, non_null(:uuid4))
      arg(:content, non_null(:string))
      arg(:format, :string, default_value: "harness")
      arg(:logical_key, :string)

      resolve(fn args, %{context: %{current_user: user}} ->
        Accounts.SessionLogs.insert(user.id, args)
      end)
    end

    defp stop_run(%{task_id: task_id, task_run_id: task_run_id}, _user)
         when is_binary(task_id) and is_binary(task_run_id),
         do: {:error, "Provide exactly one of taskId or taskRunId"}

    defp stop_run(%{task_run_id: task_run_id}, user) when is_binary(task_run_id) do
      with {:ok, task_run} <- Accounts.TaskRuns.get_by(user.id, conditions: [id: task_run_id]) do
        stop_loaded_task_run(task_run)
      end
    end

    defp stop_run(%{task_id: task_id}, user) when is_binary(task_id) do
      with {:ok, _task} <- Accounts.Tasks.find(user.id, task_id),
           {:ok, task_run} <- active_task_run_or_nil(user.id, task_id) do
        stop_loaded_task_run(task_run)
      end
    end

    defp stop_run(_args, _user), do: {:error, "Provide taskId or taskRunId"}

    defp active_task_run_or_nil(user_id, task_id) do
      case Accounts.TaskRuns.get_active_for_task(user_id, task_id) do
        {:ok, task_run} -> {:ok, task_run}
        {:error, :not_found} -> {:ok, nil}
      end
    end

    defp stop_loaded_task_run(nil), do: {:ok, nil}

    defp stop_loaded_task_run(%TaskRun{} = task_run) do
      with {:ok, stopped_run} <- Sacrum.Orchestrator.stop_task_run(task_run) do
        {:ok, stopped_task_run(stopped_run, task_run)}
      end
    end

    defp stopped_task_run(%TaskRun{} = task_run, _fallback), do: task_run
    defp stopped_task_run(:not_running, %TaskRun{} = task_run), do: task_run

    field :cancel_step_execution, :step_execution do
      arg(:step_execution_id, non_null(:uuid4))

      resolve(fn %{step_execution_id: execution_id}, %{context: %{current_user: user}} ->
        with {:ok, execution} <-
               Accounts.StepExecutions.get_by(user.id, conditions: [id: execution_id]) do
          # Only allow cancellation if the execution is in pending or in_progress status
          case execution.status do
            "queued" ->
              Accounts.StepExecutions.update(execution, %{status: "cancelled"})

            status when status in ["pending", "started", "in_progress"] ->
              with {:ok, daemon_id} <-
                     TaskRunPlacement.daemon_id_for_execution(execution),
                   {:ok, updated_execution} <-
                     Accounts.StepExecutions.update(execution, %{status: "cancelling"}),
                   :ok <-
                     CommandBroadcaster.broadcast_cancel_step(
                       updated_execution,
                       daemon_id
                     ) do
                {:ok, updated_execution}
              else
                {:error, reason} -> {:error, inspect(reason)}
              end

            _ ->
              # Execution is already completed, failed, or in another terminal state
              {:error, "Cannot cancel an execution with status: #{execution.status}"}
          end
        end
      end)
    end

    field :orchestrate_task, :task do
      arg(:task_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id}, %{context: %{current_user: user}} ->
        schedule_task_for_mutation(:orchestrate_task, task_id, user)
      end)
    end

    defp schedule_task_for_mutation(operation, task_id, user, opts \\ %{}) do
      operation_name = operation_name(operation)
      Logger.info("[#{operation_name}] Mutation called for task_id=#{task_id} user=#{user.id}")

      with {:ok, task} <- Accounts.Tasks.get_by(user.id, conditions: [id: task_id]),
           _ =
             Logger.info(
               "[#{operation_name}] Task found, workflow_id=#{task.workflow_id}, current_step_id=#{task.current_step_id}"
             ),
           :ok <- Scheduler.schedule_task(Map.put(opts, :id, task_id)) do
        Logger.info("[#{operation_name}] Scheduler accepted task #{task_id}")
        {:ok, task}
      else
        {:error, reason} -> schedule_task_error(operation, task_id, reason)
      end
    end

    @location_errors Map.new(
                       ~w(
                         checkout_not_ready location_offline location_draining location_saturated
                         location_degraded resources_unknown insufficient_resources missing_capability
                       )a,
                       &{&1, AdmissionReason.next_action(Atom.to_string(&1))}
                     )

    defp schedule_task_error(_, _, reason) when is_map_key(@location_errors, reason),
      do: {:error, Map.fetch!(@location_errors, reason)}

    defp schedule_task_error(_, _, {:missing_execution_profile, [step | _]}) do
      {:error,
       "No location can run step #{inspect(step.step_name)} of workflow " <>
         "#{inspect(step.workflow_name)}: #{BlockingStep.requirement(step)} (#{step.problem})"}
    end

    defp schedule_task_error(_, _, {:placement_policy_unmet, unmet}),
      do: {:error, "No location meets the placement policy: #{Enum.join(unmet, ", ")}"}

    defp schedule_task_error(_, _, {:dependency_inputs_unavailable, missing}) do
      {:error,
       "Work of a dependency is not available: #{Enum.join(missing, ", ")}. " <>
         AdmissionReason.next_action("dependency_inputs_unavailable")}
    end

    defp schedule_task_error(_operation, _task_id, :blocked),
      do: {:error, "Task has incomplete blockers"}

    defp schedule_task_error(operation, task_id, :not_found) do
      Logger.warning("[#{operation_name(operation)}] Task #{task_id} not found")
      {:error, "Task not found"}
    end

    defp schedule_task_error(operation, task_id, :no_workflow_assigned) do
      Logger.warning("[#{operation_name(operation)}] Task #{task_id} has no workflow")
      {:error, "Task has no workflow assigned"}
    end

    defp schedule_task_error(operation, task_id, :workspace_required) do
      Logger.warning("[#{operation_name(operation)}] Task #{task_id} has no workspace assignment")
      {:error, "Task workspace must be assigned before execution can start"}
    end

    defp schedule_task_error(operation, task_id, :daemon_unavailable) do
      Logger.warning(
        "[#{operation_name(operation)}] No connected daemon is available for task #{task_id}"
      )

      {:error, "No connected daemon is available for task execution"}
    end

    defp schedule_task_error(operation, task_id, :daemon_not_found) do
      Logger.warning(
        "[#{operation_name(operation)}] Task #{task_id} references an unknown daemon"
      )

      {:error, "Task workspace daemon not found"}
    end

    defp schedule_task_error(operation, task_id, :daemon_not_enrolled) do
      Logger.warning(
        "[#{operation_name(operation)}] Task #{task_id} references an unenrolled daemon"
      )

      {:error, "Task workspace daemon is not enrolled"}
    end

    defp schedule_task_error(:run_workflow, task_id, :task_already_completed) do
      Logger.warning("[runWorkflow] Task #{task_id} already completed")
      {:error, "Cannot run a completed task"}
    end

    defp schedule_task_error(:orchestrate_task, task_id, :task_already_completed) do
      Logger.warning("[orchestrateTask] Task #{task_id} already completed")
      {:error, "Cannot orchestrate a completed task"}
    end

    defp schedule_task_error(:run_workflow, task_id, :orchestrator_already_running) do
      Logger.warning("[runWorkflow] Task #{task_id} workflow run already running")
      {:error, "Workflow run is already running for this task"}
    end

    defp schedule_task_error(:orchestrate_task, task_id, :orchestrator_already_running) do
      Logger.warning("[orchestrateTask] Task #{task_id} orchestrator already running")
      {:error, "Orchestration is already running for this task"}
    end

    defp schedule_task_error(:run_workflow, task_id, reason) do
      Logger.error("[runWorkflow] Failed for task #{task_id}: #{inspect(reason)}")
      {:error, "Failed to start workflow run: #{inspect(reason)}"}
    end

    defp schedule_task_error(:orchestrate_task, task_id, reason) do
      Logger.error("[orchestrateTask] Failed for task #{task_id}: #{inspect(reason)}")
      {:error, "Failed to schedule task: #{inspect(reason)}"}
    end

    defp operation_name(:run_workflow), do: "runWorkflow"
    defp operation_name(:orchestrate_task), do: "orchestrateTask"
  end

  defp history_cursor(args) do
    case {Map.get(args, :after_updated_at), Map.get(args, :after_id)} do
      {nil, nil} ->
        {:ok, nil}

      {updated_at, id} when not is_nil(updated_at) and not is_nil(id) ->
        {:ok, %{updated_at: updated_at, id: id}}

      _ ->
        {:error, "afterUpdatedAt and afterId must be provided together"}
    end
  end

  defp history_result({:error, :invalid_limit}),
    do: {:error, "limit must be between 1 and #{Accounts.TaskRuns.max_history_page_size()}"}

  defp history_result(result), do: result

  defp legacy_read_limit_error(:task_run_trace) do
    {:error,
     %{
       message:
         "TaskRun trace exceeds safe legacy read limit; use taskRunLogHistory for paginated reads",
       code: "history_read_limit_exceeded"
     }}
  end

  defp legacy_read_limit_error(:session_logs) do
    {:error,
     %{
       message:
         "Session logs exceed safe legacy read limit; use taskRunLogHistory for paginated reads",
       code: "history_read_limit_exceeded"
     }}
  end

  defp trace_projection_opts(resolution) do
    projected = Absinthe.Resolution.project(resolution)

    execution_fields =
      Enum.filter(projected, &(&1.schema_node.identifier == :step_executions))

    [
      include_step_executions: execution_fields != [],
      include_session_logs: Enum.any?(projected, &(&1.schema_node.identifier == :session_logs)),
      preload_execution_logs:
        Enum.any?(execution_fields, &selection_includes?(&1.selections, :session_logs))
    ]
  end

  defp selection_includes?(selections, identifier) do
    Enum.any?(selections, fn
      %Absinthe.Blueprint.Document.Field{schema_node: %{identifier: ^identifier}} ->
        true

      %Absinthe.Blueprint.Document.Fragment.Inline{selections: nested} ->
        selection_includes?(nested, identifier)

      %Absinthe.Blueprint.Document.Fragment.Spread{} ->
        true

      _ ->
        false
    end)
  end
end
