defmodule Sacrum.Accounts.TaskRuns do
  @moduledoc """
  User-scoped task run operations.
  """

  use Sacrum.GenericResource,
    repo: Sacrum.Repo.TaskRuns,
    preloads: [],
    default_order: [desc: :inserted_at]

  alias Sacrum.Accounts.{Projects, Tasks}
  alias Sacrum.Repo.Artifacts, as: ArtifactsRepo
  alias Sacrum.Repo.Schemas.{SessionLog, StepExecution, TaskRun}
  alias Sacrum.Repo.TaskRuns, as: TaskRunsRepo
  alias Sacrum.TaskRuns.{Evidence, LogHistory, Redaction}

  defdelegate observation(user_id, project_id, run_id), to: TaskRunsRepo

  @default_history_page_size 50
  @max_history_page_size 200

  @type history_page :: %{
          entries: [TaskRunsRepo.history_entry()],
          has_more: boolean(),
          hidden_completed_count: non_neg_integer()
        }

  @type timeline_page :: %{
          entries: [TaskRun.t()],
          has_more: boolean(),
          next_cursor: String.t() | nil
        }

  @type execution_index_page :: %{
          task_run: TaskRun.t(),
          entries: [TaskRunsRepo.log_history_execution()],
          has_more: boolean(),
          next_cursor: String.t() | nil
        }

  @type execution_log_history_page :: %{
          task_run: TaskRun.t(),
          step_execution: TaskRunsRepo.log_history_execution(),
          entries: [TaskRunsRepo.log_history_log()],
          has_more: boolean(),
          next_cursor: String.t() | nil
        }

  @type log_history_page :: %{
          task_run: TaskRun.t(),
          entries: [TaskRunsRepo.log_history_entry()],
          has_more: boolean(),
          next_cursor: String.t() | nil
        }

  @type trace_result :: %{
          root_task_run_id: String.t(),
          task_runs: [TaskRun.t()],
          step_executions: [StepExecution.t()],
          session_logs: [SessionLog.t()]
        }

  @spec insert(String.t(), String.t(), String.t(), map()) ::
          {:ok, TaskRun.t()} | {:error, Ecto.Changeset.t()}
  def insert(user_id, project_id, task_id, attrs \\ %{})
      when is_binary(user_id) and is_binary(project_id) and is_binary(task_id) and is_map(attrs) do
    TaskRunsRepo.insert(user_id, project_id, task_id, attrs)
  end

  @spec update(TaskRun.t(), map()) ::
          {:ok, TaskRun.t()} | {:error, Ecto.Changeset.t() | :task_run_not_found}
  def update(%TaskRun{} = task_run, attrs) do
    TaskRunsRepo.update(task_run, attrs)
  end

  @spec get_concurrency_scope(TaskRun.t()) ::
          {:ok, TaskRunsRepo.concurrency_scope()} | {:error, :not_found}
  defdelegate get_concurrency_scope(task_run), to: TaskRunsRepo

  @spec get_active_for_task(String.t(), String.t()) :: {:ok, TaskRun.t()} | {:error, :not_found}
  def get_active_for_task(user_id, task_id) when is_binary(user_id) and is_binary(task_id) do
    TaskRunsRepo.fetch_active(conditions: [user_id: user_id, task_id: task_id])
  end

  @spec get_in_scope(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, TaskRun.t()} | {:error, :not_found}
  defdelegate get_in_scope(user_id, project_id, task_id, task_run_id),
    to: TaskRunsRepo,
    as: :fetch_in_scope

  @spec list_active_for_tasks(String.t(), [String.t()]) :: [TaskRun.t()]
  defdelegate list_active_for_tasks(user_id, task_ids), to: TaskRunsRepo

  @spec list_active_for_project(String.t(), String.t()) :: [TaskRun.t()]
  defdelegate list_active_for_project(user_id, project_id), to: TaskRunsRepo

  @spec list_step_executions(String.t(), String.t()) :: [StepExecution.t()]
  def list_step_executions(user_id, task_run_id)
      when is_binary(user_id) and is_binary(task_run_id) do
    TaskRunsRepo.list_step_executions_for_run(user_id, task_run_id)
  end

  @spec list_step_executions_for_run(String.t(), String.t()) :: [StepExecution.t()]
  defdelegate list_step_executions_for_run(user_id, task_run_id), to: TaskRunsRepo

  @spec list_step_executions_for_run(String.t(), String.t(), String.t(), String.t()) :: [
          StepExecution.t()
        ]
  defdelegate list_step_executions_for_run(user_id, project_id, task_id, task_run_id),
    to: TaskRunsRepo

  @spec list_session_logs_for_run(String.t(), String.t()) :: [SessionLog.t()]
  defdelegate list_session_logs_for_run(user_id, task_run_id), to: TaskRunsRepo

  @spec subtree_execution_summary(String.t(), String.t()) ::
          {:ok, TaskRunsRepo.subtree_execution_summary()} | {:error, :not_found}
  defdelegate subtree_execution_summary(user_id, task_id), to: TaskRunsRepo

  @spec max_history_page_size() :: pos_integer()
  def max_history_page_size, do: @max_history_page_size

  @spec max_log_history_page_size() :: pos_integer()
  def max_log_history_page_size, do: LogHistory.max_limit()

  @spec resolve_for_task(String.t(), String.t(), String.t() | nil) ::
          {:ok, TaskRun.t() | nil} | {:error, :not_found}
  def resolve_for_task(user_id, task_id, task_run_id \\ nil)
      when is_binary(user_id) and is_binary(task_id) do
    with {:ok, _task} <- Tasks.find(user_id, task_id) do
      TaskRunsRepo.resolve_for_task(user_id, task_id, task_run_id)
    end
  end

  @doc """
  Page through a project's runs in every status, newest first.

  Runs keep their position when they change, so a cursor held across a
  disconnect resumes without repeating or skipping an older run. Outcome
  contexts have credentials masked.

  Options are `:cursor`, `:limit`, `:task_id` and `:root_task_run_id`. The last
  selects a root run and every descendant.
  """
  @spec list_timeline(String.t(), String.t(), keyword()) ::
          {:ok, timeline_page()} | {:error, :not_found | :invalid_limit | :invalid_cursor}
  def list_timeline(user_id, project_id, opts \\ [])
      when is_binary(user_id) and is_binary(project_id) and is_list(opts) do
    with {:ok, limit} <- LogHistory.validate_limit(Keyword.get(opts, :limit)),
         {:ok, cursor} <- LogHistory.decode_run_cursor(Keyword.get(opts, :cursor)),
         {:ok, _project} <- Projects.get_by(user_id, conditions: [id: project_id]) do
      filters = Keyword.take(opts, [:task_id, :root_task_run_id])
      rows = TaskRunsRepo.list_timeline(user_id, project_id, filters, cursor, limit + 1)

      runs = Enum.map(rows, &redact_outcome/1)

      {:ok, item_page(runs, limit, &LogHistory.encode_run_cursor/1)}
    end
  end

  defp redact_outcome(run) do
    {context, _redacted} = Redaction.redact(run.outcome_context)
    %{run | outcome_context: context}
  end

  # `rows` holds one row beyond the page when older ones exist.
  defp item_page(rows, limit, encode_cursor) do
    {entries, rest} = Enum.split(rows, limit)
    has_more = rest != []

    %{
      entries: entries,
      has_more: has_more,
      next_cursor: if(has_more, do: entries |> List.last() |> encode_cursor.())
    }
  end

  @doc "Original evidence for one execution of a run. See `Sacrum.TaskRuns.Evidence`."
  @spec get_execution_evidence(String.t(), String.t(), String.t()) ::
          {:ok, %{step_execution: TaskRunsRepo.log_history_execution(), evidence: Evidence.t()}}
          | {:error, :not_found}
  def get_execution_evidence(user_id, task_run_id, step_execution_id) do
    with {:ok, summary} <- get_execution_summary_for_run(user_id, task_run_id, step_execution_id),
         {:ok, execution} <-
           TaskRunsRepo.fetch_execution_for_run(user_id, task_run_id, step_execution_id) do
      evidence = Evidence.build(execution, ArtifactsRepo.list_produced(execution))
      {:ok, %{step_execution: summary, evidence: evidence}}
    end
  end

  @spec list_execution_index_for_run(String.t(), String.t(), keyword()) ::
          {:ok, execution_index_page()} | {:error, :not_found | :invalid_limit | :invalid_cursor}
  def list_execution_index_for_run(user_id, task_run_id, opts \\ [])
      when is_binary(user_id) and is_binary(task_run_id) and is_list(opts) do
    with {:ok, limit} <- LogHistory.validate_limit(Keyword.get(opts, :limit)),
         {:ok, cursor} <- LogHistory.decode_execution_cursor(Keyword.get(opts, :cursor)),
         {:ok, task_run} <- get_by(user_id, conditions: [id: task_run_id]) do
      rows = TaskRunsRepo.list_execution_index_for_run(user_id, task_run.id, cursor, limit + 1)
      page = item_page(rows, limit, &LogHistory.encode_execution_cursor/1)

      {:ok, Map.put(page, :task_run, task_run)}
    end
  end

  @spec get_execution_summary_for_run(String.t(), String.t(), String.t()) ::
          {:ok, TaskRunsRepo.log_history_execution()} | {:error, :not_found}
  def get_execution_summary_for_run(user_id, task_run_id, step_execution_id)
      when is_binary(user_id) and is_binary(task_run_id) and is_binary(step_execution_id) do
    with {:ok, task_run} <- get_by(user_id, conditions: [id: task_run_id]) do
      TaskRunsRepo.fetch_execution_summary_for_run(user_id, task_run.id, step_execution_id)
    end
  end

  @spec list_log_history_for_execution(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, execution_log_history_page()}
          | {:error,
             :not_found
             | :invalid_limit
             | :invalid_cursor
             | :invalid_max_bytes
             | :invalid_max_entry_bytes}
  def list_log_history_for_execution(user_id, task_run_id, step_execution_id, opts \\ [])
      when is_binary(user_id) and is_binary(task_run_id) and is_binary(step_execution_id) and
             is_list(opts) do
    with {:ok, limit} <- LogHistory.validate_limit(Keyword.get(opts, :limit)),
         {:ok, max_bytes} <- LogHistory.validate_max_bytes(Keyword.get(opts, :max_bytes)),
         {:ok, max_entry_bytes} <-
           LogHistory.validate_max_entry_bytes(Keyword.get(opts, :max_entry_bytes), max_bytes),
         {:ok, cursor} <- LogHistory.decode_log_cursor(Keyword.get(opts, :cursor)),
         {:ok, task_run} <- get_by(user_id, conditions: [id: task_run_id]),
         {:ok, step_execution} <-
           TaskRunsRepo.fetch_execution_summary_for_run(user_id, task_run.id, step_execution_id) do
      {entries, has_more} =
        TaskRunsRepo.list_log_history_for_execution(
          user_id,
          task_run.id,
          step_execution.id,
          cursor,
          limit,
          max_bytes,
          max_entry_bytes
        )

      next_cursor =
        if has_more do
          entries
          |> List.last()
          |> LogHistory.encode_log_cursor()
        end

      {:ok,
       %{
         task_run: task_run,
         step_execution: step_execution,
         entries: entries,
         has_more: has_more,
         next_cursor: next_cursor
       }}
    end
  end

  @spec list_log_history_for_run(String.t(), String.t(), keyword()) ::
          {:ok, log_history_page()}
          | {:error,
             :not_found
             | :invalid_limit
             | :invalid_cursor
             | :invalid_max_bytes
             | :invalid_max_entry_bytes}
  def list_log_history_for_run(user_id, task_run_id, opts \\ [])
      when is_binary(user_id) and is_binary(task_run_id) and is_list(opts) do
    with {:ok, limit} <- LogHistory.validate_limit(Keyword.get(opts, :limit)),
         {:ok, max_bytes} <- LogHistory.validate_max_bytes(Keyword.get(opts, :max_bytes)),
         {:ok, max_entry_bytes} <-
           LogHistory.validate_max_entry_bytes(Keyword.get(opts, :max_entry_bytes), max_bytes),
         {:ok, cursor} <- LogHistory.decode_cursor(Keyword.get(opts, :cursor)),
         {:ok, task_run} <- get_by(user_id, conditions: [id: task_run_id]) do
      {entries, has_more} =
        TaskRunsRepo.list_log_history_for_run(
          user_id,
          task_run.id,
          cursor,
          limit,
          max_bytes,
          max_entry_bytes
        )

      next_cursor =
        if has_more do
          entries
          |> List.last()
          |> LogHistory.cursor_from_entry()
          |> LogHistory.encode_cursor()
        end

      {:ok,
       %{
         task_run: task_run,
         entries: entries,
         has_more: has_more,
         next_cursor: next_cursor
       }}
    end
  end

  @spec get_trace(String.t(), String.t(), keyword()) ::
          {:ok, trace_result()} | {:error, :not_found | :history_read_limit_exceeded}
  def get_trace(user_id, task_run_id, opts \\ [])
      when is_binary(user_id) and is_binary(task_run_id) and is_list(opts) do
    include_executions = Keyword.get(opts, :include_step_executions, true)
    include_logs = Keyword.get(opts, :include_session_logs, true)
    preload_execution_logs = Keyword.get(opts, :preload_execution_logs, false)
    load_logs = include_logs or preload_execution_logs

    with {:ok, task_run} <- get_by(user_id, conditions: [id: task_run_id]),
         :ok <- enforce_trace_limits(user_id, task_run.id, include_executions, load_logs, opts) do
      session_logs =
        if load_logs,
          do: TaskRunsRepo.list_session_logs_for_run(user_id, task_run.id),
          else: []

      step_executions =
        if include_executions do
          executions = TaskRunsRepo.list_step_executions_for_run(user_id, task_run.id)
          maybe_attach_execution_logs(executions, session_logs, preload_execution_logs)
        else
          []
        end

      {:ok,
       %{
         root_task_run_id: task_run.id,
         task_runs: [task_run],
         step_executions: step_executions,
         session_logs: if(include_logs, do: session_logs, else: [])
       }}
    end
  end

  defp enforce_trace_limits(_user_id, _task_run_id, false, false, _opts), do: :ok

  defp enforce_trace_limits(user_id, task_run_id, include_executions, load_logs, opts) do
    limits = LogHistory.legacy_limits(opts)
    stats = TaskRunsRepo.trace_read_stats(user_id, task_run_id)

    total_bytes =
      if(include_executions, do: stats.execution_bytes, else: 0) +
        if(load_logs, do: stats.log_bytes, else: 0)

    checked_stats = %{
      execution_count: if(include_executions, do: stats.execution_count, else: 0),
      log_count: if(load_logs, do: stats.log_count, else: 0),
      total_bytes: total_bytes
    }

    if LogHistory.exceeds_legacy_limits?(checked_stats, limits),
      do: {:error, :history_read_limit_exceeded},
      else: :ok
  end

  defp maybe_attach_execution_logs(executions, _session_logs, false), do: executions

  defp maybe_attach_execution_logs(executions, session_logs, true) do
    logs_by_execution = Enum.group_by(session_logs, & &1.step_execution_id)

    Enum.map(executions, fn execution ->
      %{execution | session_logs: Map.get(logs_by_execution, execution.id, [])}
    end)
  end

  @doc """
  Page through a project's run history, most recently updated first.

  Options:

    * `:cursor` - the `updated_at`/`id` of the last entry the caller already
      holds; results start strictly after it.
    * `:limit` - page size, 1 to #{@max_history_page_size}; defaults to
      #{@default_history_page_size}.
    * `:include_completed` - include runs of completed tasks and runs that
      finished `completed` or `stopped`; defaults to `false`.
    * `:search` - matches a run or task id prefix, or a task title substring,
      case-insensitively. Blank searches match everything.

  `hidden_completed_count` counts the matching finished runs of open tasks that the completed
  filter hides; it is zero when completed history is included.
  """
  @spec list_history_for_project(String.t(), String.t(), keyword()) ::
          {:ok, history_page()} | {:error, :not_found | :invalid_limit}
  def list_history_for_project(user_id, project_id, opts \\ [])
      when is_binary(user_id) and is_binary(project_id) and is_list(opts) do
    limit = Keyword.get(opts, :limit) || @default_history_page_size
    include_completed = Keyword.get(opts, :include_completed, false)
    search = normalize_search(Keyword.get(opts, :search))

    with :ok <- validate_history_limit(limit),
         {:ok, _project} <- Projects.get_by(user_id, conditions: [id: project_id]) do
      rows =
        TaskRunsRepo.list_history_for_project(
          user_id,
          project_id,
          Keyword.get(opts, :cursor),
          limit + 1,
          include_completed,
          search
        )

      {entries, rest} = Enum.split(rows, limit)

      hidden_completed_count =
        if include_completed,
          do: 0,
          else: TaskRunsRepo.count_hidden_completed_history(user_id, project_id, search)

      {:ok,
       %{entries: entries, has_more: rest != [], hidden_completed_count: hidden_completed_count}}
    end
  end

  defp normalize_search(search) when is_binary(search),
    do: search |> String.trim() |> String.downcase()

  defp normalize_search(_search), do: nil

  defp validate_history_limit(limit)
       when is_integer(limit) and limit in 1..@max_history_page_size,
       do: :ok

  defp validate_history_limit(_limit), do: {:error, :invalid_limit}
end
