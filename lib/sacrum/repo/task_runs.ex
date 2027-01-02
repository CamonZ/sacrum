defmodule Sacrum.Repo.TaskRuns do
  @moduledoc """
  Database operations for durable task orchestration runs.
  """

  use Sacrum.GenericRepo, schema: Sacrum.Repo.Schemas.TaskRun

  import Ecto.Query
  alias Sacrum.Repo

  alias Sacrum.Repo.Schemas.{
    Daemon,
    ProjectLocation,
    SessionLog,
    StepExecution,
    Task,
    TaskRun,
    Workflow
  }

  alias Sacrum.Repo.{StepAttempts, TaskHierarchy}
  alias Sacrum.TaskRuns.LogHistory
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus

  @type concurrency_scope :: %{id: String.t(), max_concurrency: pos_integer() | nil}

  @typedoc "The `updated_at`/`id` of the last history entry a caller already holds."
  @type history_cursor :: %{updated_at: DateTime.t(), id: String.t()}

  @typedoc "Task fields the run-history sidebar needs to label and group a run."
  @type history_task :: %{
          id: String.t(),
          title: String.t(),
          level: String.t(),
          parent_id: String.t() | nil,
          workflow_id: String.t(),
          workflow_name: String.t(),
          completed_at: DateTime.t() | nil
        }

  @type history_entry :: %{
          task_run: TaskRun.t(),
          task: history_task(),
          request: %{pinned_location_id: String.t() | nil, placement_requirements: [String.t()]},
          checkout: ProjectLocation.t() | nil
        }

  @type log_history_execution :: %{
          id: String.t(),
          task_id: String.t(),
          task_run_id: String.t(),
          workflow_id: String.t() | nil,
          step_id: String.t() | nil,
          step_name: String.t(),
          step_type: atom(),
          status: String.t() | nil,
          model: String.t() | nil,
          model_provider: String.t() | nil,
          harness: String.t() | nil,
          duration_ms: integer() | nil,
          conversation_root_execution_id: String.t() | nil,
          forked_from_execution_id: String.t() | nil,
          attempt: pos_integer(),
          retry_of_execution_id: String.t() | nil,
          has_logs: boolean(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type log_history_log :: %{
          id: String.t(),
          step_execution_id: String.t(),
          project_id: String.t(),
          content: String.t() | nil,
          content_bytes: non_neg_integer(),
          oversized: boolean(),
          format: String.t(),
          logical_key: String.t() | nil,
          item_started_at: DateTime.t() | nil,
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type log_history_entry :: %{
          session_log: log_history_log(),
          step_execution: log_history_execution()
        }

  @type trace_read_stats :: %{
          execution_count: non_neg_integer(),
          execution_bytes: non_neg_integer(),
          log_count: non_neg_integer(),
          log_bytes: non_neg_integer()
        }

  @type subtree_run_target :: %{task_id: String.t(), task_run_id: String.t()}

  @type subtree_execution_summary :: %{
          total_runs: non_neg_integer(),
          total_executions: non_neg_integer(),
          latest_run: subtree_run_target() | nil
        }

  # Finished runs that count as completed history; failed runs stay visible.
  @completed_history_statuses [:completed, :stopped]

  @spec insert(String.t(), String.t(), String.t(), map()) ::
          {:ok, TaskRun.t()} | {:error, Ecto.Changeset.t()}
  def insert(user_id, project_id, task_id, attrs)
      when is_binary(user_id) and is_binary(project_id) and is_binary(task_id) and is_map(attrs) do
    if Repo.in_transaction?() do
      insert_locked(user_id, project_id, task_id, attrs)
    else
      insert_with_task_lock(user_id, project_id, task_id, attrs)
    end
  end

  defp insert_with_task_lock(user_id, project_id, task_id, attrs) do
    Repo.transaction(fn ->
      case Repo.one(from t in Task, where: t.id == ^task_id, lock: "FOR UPDATE") do
        nil -> Repo.rollback(:task_not_found)
        _task -> insert_locked!(user_id, project_id, task_id, attrs)
      end
    end)
  end

  @doc "Inserts a task run when the caller already holds the task lock."
  @spec insert_locked(String.t(), String.t(), String.t(), map()) ::
          {:ok, TaskRun.t()} | {:error, Ecto.Changeset.t()}
  def insert_locked(user_id, project_id, task_id, attrs)
      when is_binary(user_id) and is_binary(project_id) and is_binary(task_id) and is_map(attrs) do
    case insert_locked_result(user_id, project_id, task_id, attrs) do
      {:ok, task_run} -> {:ok, task_run}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp insert_locked!(user_id, project_id, task_id, attrs) do
    case insert_locked_result(user_id, project_id, task_id, attrs) do
      {:ok, task_run} -> task_run
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp insert_locked_result(user_id, project_id, task_id, attrs) do
    placement =
      if attrs[:parent_task_run_id] || attrs["parent_task_run_id"] do
        %{}
      else
        identity = workspace_identity(user_id, project_id, task_id) || %{}

        Map.put(identity, :distributed_tickets, distribute_new_trees?())
      end

    changeset =
      TaskRun.create_changeset(
        struct(
          %TaskRun{user_id: user_id, project_id: project_id, task_id: task_id},
          placement
        ),
        attrs
      )

    with {:ok, task_run} <- Repo.insert(changeset) do
      :ok = withdraw_publication(task_id)
      {:ok, task_run}
    end
  end

  @doc "Clears what earlier runs published, because a new run supersedes their work."
  @spec withdraw_publication(String.t()) :: :ok
  def withdraw_publication(task_id) do
    published = from t in Task, where: t.id == ^task_id and t.published_revisions != ^[]
    Repo.update_all(published, set: [published_revisions: [], updated_at: DateTime.utc_now()])
    :ok
  end

  @doc """
  The task's newest active run and whether its tree distributes tickets. Without a run,
  the policy its next one would be created with.
  """
  @spec active_tree(Task.t()) :: {String.t() | nil, boolean()}
  def active_tree(%Task{} = task) do
    query =
      from r in TaskRun,
        join: root in TaskRun,
        on: root.id == coalesce(r.root_task_run_id, r.id),
        where: r.task_id == ^task.id and r.user_id == ^task.user_id,
        where: r.status in ^TaskRunStatus.active_statuses(),
        order_by: [desc: r.inserted_at],
        limit: 1,
        select: {r.id, root.distributed_tickets}

    Repo.one(query) || {nil, distribute_new_trees?()}
  end

  @doc "The placement policy a root run created now would record."
  @spec distribute_new_trees?() :: boolean()
  def distribute_new_trees?, do: Application.get_env(:sacrum, :distributed_tickets, true)

  @doc "Check after disabling admissions on all nodes, before deploying a root-only worker."
  @spec check_placement_downgrade() :: :ok | {:error, atom()}
  def check_placement_downgrade do
    active = TaskRunStatus.active_statuses()

    distributed =
      from r in TaskRun,
        join: root in TaskRun,
        on: root.id == coalesce(r.root_task_run_id, r.id),
        where: root.distributed_tickets and r.status in ^active

    cond do
      distribute_new_trees?() ->
        {:error, :distributed_admissions_enabled}

      Repo.exists?(distributed) ->
        {:error, :distributed_runs_active}

      true ->
        :ok
    end
  end

  defp workspace_identity(user_id, project_id, task_id) do
    Repo.one(
      from t in Task,
        join: d in Daemon,
        on: d.id == t.workspace_daemon_id and d.user_id == t.user_id,
        where: t.id == ^task_id and t.project_id == ^project_id and t.user_id == ^user_id,
        select: %{actual_daemon_id: d.id, actual_location_id: d.location_id}
    )
  end

  @spec fetch_locked(binary()) :: {:ok, TaskRun.t()} | {:error, :task_run_not_found}
  def fetch_locked(id) when is_binary(id) do
    case Repo.one(from r in TaskRun, where: r.id == ^id, lock: "FOR UPDATE") do
      nil -> {:error, :task_run_not_found}
      run -> {:ok, run}
    end
  end

  @spec update(TaskRun.t(), map()) ::
          {:ok, TaskRun.t()} | {:error, Ecto.Changeset.t() | :task_run_not_found}
  def update(%TaskRun{id: id}, attrs) do
    Repo.transact(fn ->
      with {:ok, run} <- fetch_locked(id) do
        run |> TaskRun.update_changeset(attrs) |> Repo.update()
      end
    end)
  end

  @spec get_concurrency_scope(TaskRun.t()) ::
          {:ok, concurrency_scope()} | {:error, :not_found}
  def get_concurrency_scope(%TaskRun{root_task_run_id: nil, id: id, max_concurrency: limit}) do
    {:ok, %{id: id, max_concurrency: limit}}
  end

  def get_concurrency_scope(%TaskRun{root_task_run_id: root_task_run_id}) do
    case Repo.get(TaskRun, root_task_run_id) do
      %TaskRun{id: id, max_concurrency: limit} ->
        {:ok, %{id: id, max_concurrency: limit}}

      nil ->
        {:error, :not_found}
    end
  end

  @spec fetch_active(keyword()) :: {:ok, TaskRun.t()} | {:error, :not_found}
  def fetch_active(opts) when is_list(opts) do
    conditions = Keyword.fetch!(opts, :conditions)

    query =
      TaskRun
      |> apply_conditions(conditions)
      |> where([tr], tr.status in ^TaskRunStatus.active_statuses())
      |> order_by([tr], desc: tr.inserted_at)
      |> limit(1)

    case Repo.one(query) do
      nil -> {:error, :not_found}
      task_run -> {:ok, task_run}
    end
  end

  @doc "Locks owned runs and runs whose lineage references them before task deletion."
  @spec lock_for_task_deletion([String.t()]) :: [TaskRun.t()]
  def lock_for_task_deletion(task_ids) do
    owned_runs =
      Repo.all(
        from(tr in TaskRun,
          where: tr.task_id in ^task_ids,
          order_by: tr.id,
          lock: "FOR UPDATE"
        )
      )

    owned_ids = Enum.map(owned_runs, & &1.id)

    # Read links only after locking their targets, so new linked runs cannot
    # commit between the active-run check and lineage nullification.
    linked_runs =
      Repo.all(
        from(tr in TaskRun,
          where:
            tr.id not in ^owned_ids and
              (tr.parent_task_run_id in ^owned_ids or tr.root_task_run_id in ^owned_ids),
          order_by: tr.id,
          lock: "FOR UPDATE"
        )
      )

    owned_runs ++ linked_runs
  end

  @spec fetch_in_scope(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, TaskRun.t()} | {:error, :not_found}
  def fetch_in_scope(user_id, project_id, task_id, task_run_id)
      when is_binary(user_id) and is_binary(project_id) and is_binary(task_id) and
             is_binary(task_run_id) do
    query =
      from(tr in TaskRun,
        where:
          tr.id == ^task_run_id and tr.user_id == ^user_id and tr.project_id == ^project_id and
            tr.task_id == ^task_id,
        limit: 1
      )

    case Repo.one(query) do
      nil -> {:error, :not_found}
      task_run -> {:ok, task_run}
    end
  end

  @spec list_active_for_tasks(String.t(), [String.t()]) :: [TaskRun.t()]
  def list_active_for_tasks(_user_id, []), do: []

  def list_active_for_tasks(user_id, task_ids)
      when is_binary(user_id) and is_list(task_ids) do
    task_ids = Enum.uniq(task_ids)

    TaskRun
    |> where([tr], tr.user_id == ^user_id)
    |> where([tr], tr.task_id in ^task_ids)
    |> where([tr], tr.status in ^TaskRunStatus.active_statuses())
    |> order_by([tr], desc: tr.inserted_at)
    |> Repo.all()
    |> Repo.preload(:latest_step_execution)
  end

  @spec list_active_for_project(String.t(), String.t()) :: [TaskRun.t()]
  def list_active_for_project(user_id, project_id)
      when is_binary(user_id) and is_binary(project_id) do
    TaskRun
    |> where([tr], tr.user_id == ^user_id)
    |> where([tr], tr.project_id == ^project_id)
    |> where([tr], tr.status in ^TaskRunStatus.active_statuses())
    |> order_by([tr], desc: tr.inserted_at)
    |> Repo.all()
    |> Repo.preload(:latest_step_execution)
  end

  @spec list_step_executions_for_run(String.t(), String.t()) :: [StepExecution.t()]
  def list_step_executions_for_run(user_id, task_run_id)
      when is_binary(user_id) and is_binary(task_run_id) do
    StepExecution
    |> where([e], e.user_id == ^user_id)
    |> where([e], e.task_run_id == ^task_run_id)
    |> order_by([e], asc: e.inserted_at, asc: e.id)
    |> Repo.all()
  end

  @spec list_step_executions_for_run(String.t(), String.t(), String.t(), String.t()) :: [
          StepExecution.t()
        ]
  def list_step_executions_for_run(user_id, project_id, task_id, task_run_id)
      when is_binary(user_id) and is_binary(project_id) and is_binary(task_id) and
             is_binary(task_run_id) do
    StepExecution
    |> where([e], e.user_id == ^user_id)
    |> where([e], e.project_id == ^project_id)
    |> where([e], e.task_id == ^task_id)
    |> where([e], e.task_run_id == ^task_run_id)
    |> order_by([e], asc: e.inserted_at, asc: e.id)
    |> Repo.all()
  end

  @spec list_session_logs_for_run(String.t(), String.t()) :: [SessionLog.t()]
  def list_session_logs_for_run(user_id, task_run_id)
      when is_binary(user_id) and is_binary(task_run_id) do
    StepExecution
    |> where([e], e.user_id == ^user_id)
    |> where([e], e.task_run_id == ^task_run_id)
    |> join(:inner, [e], log in SessionLog,
      on:
        log.step_execution_id == e.id and log.user_id == ^user_id and
          log.project_id == e.project_id
    )
    |> order_by(
      [e, log],
      asc: e.inserted_at,
      asc: e.id,
      asc: log.inserted_at,
      asc: log.id
    )
    |> select([_e, log], log)
    |> Repo.all()
  end

  @spec resolve_for_task(String.t(), String.t(), String.t() | nil) ::
          {:ok, TaskRun.t() | nil} | {:error, :not_found}
  def resolve_for_task(user_id, task_id, task_run_id)
      when is_binary(user_id) and is_binary(task_id) and is_binary(task_run_id) do
    query =
      from(tr in TaskRun,
        where: tr.user_id == ^user_id and tr.task_id == ^task_id and tr.id == ^task_run_id,
        limit: 1
      )

    case Repo.one(query) do
      nil -> {:error, :not_found}
      task_run -> {:ok, task_run}
    end
  end

  def resolve_for_task(user_id, task_id, nil)
      when is_binary(user_id) and is_binary(task_id) do
    active =
      TaskRun
      |> where(
        [tr],
        tr.user_id == ^user_id and tr.task_id == ^task_id and
          tr.status in ^TaskRunStatus.active_statuses()
      )
      |> order_by([tr], desc: tr.inserted_at, desc: tr.id)
      |> limit(1)
      |> Repo.one()

    case active do
      %TaskRun{} = run ->
        {:ok, run}

      nil ->
        latest =
          TaskRun
          |> where([tr], tr.user_id == ^user_id and tr.task_id == ^task_id)
          |> order_by(
            [tr],
            desc: fragment("COALESCE(?, ?)", tr.started_at, tr.inserted_at),
            desc: tr.id
          )
          |> limit(1)
          |> Repo.one()

        {:ok, latest}
    end
  end

  @doc """
  Lists a project's runs in every status, newest first by insertion, which no
  later write changes. `filters` narrows them to one `:task_id` or to the tree
  of one `:root_task_run_id`, including the root.
  """
  @spec list_timeline(
          String.t(),
          String.t(),
          keyword(),
          LogHistory.item_cursor() | nil,
          pos_integer()
        ) :: [TaskRun.t()]
  def list_timeline(user_id, project_id, filters, cursor, limit)
      when is_binary(user_id) and is_binary(project_id) and is_integer(limit) and limit > 0 do
    TaskRun
    |> where([tr], tr.user_id == ^user_id and tr.project_id == ^project_id)
    |> where(^Enum.reduce(filters, dynamic(true), &timeline_filter/2))
    |> filter_item_before(cursor)
    |> order_by([tr], desc: tr.inserted_at, desc: tr.id)
    |> limit(^limit)
    |> Repo.all()
  end

  defp timeline_filter({_filter, nil}, matching), do: matching

  defp timeline_filter({:task_id, id}, matching),
    do: dynamic([tr], ^matching and tr.task_id == ^id)

  defp timeline_filter({:root_task_run_id, id}, matching),
    do: dynamic([tr], ^matching and (tr.id == ^id or tr.root_task_run_id == ^id))

  @spec list_execution_index_for_run(
          String.t(),
          String.t(),
          LogHistory.item_cursor() | nil,
          pos_integer()
        ) :: [log_history_execution()]
  def list_execution_index_for_run(user_id, task_run_id, cursor, limit)
      when is_binary(user_id) and is_binary(task_run_id) and is_integer(limit) and limit > 0 do
    StepExecution
    |> from(as: :execution)
    |> where([e], e.user_id == ^user_id and e.task_run_id == ^task_run_id)
    |> filter_item_before(cursor)
    |> order_by([e], desc: e.inserted_at, desc: e.id)
    |> limit(^limit)
    |> StepAttempts.join_run(task_run_id)
    |> select_execution_summary()
    |> Repo.all()
  end

  @spec fetch_execution_summary_for_run(String.t(), String.t(), String.t()) ::
          {:ok, log_history_execution()} | {:error, :not_found}
  def fetch_execution_summary_for_run(user_id, task_run_id, step_execution_id)
      when is_binary(user_id) and is_binary(task_run_id) and is_binary(step_execution_id) do
    query =
      StepExecution
      |> from(as: :execution)
      |> where(
        [e],
        e.user_id == ^user_id and e.task_run_id == ^task_run_id and e.id == ^step_execution_id
      )
      |> limit(1)
      |> StepAttempts.join_run(task_run_id)
      |> select_execution_summary()

    case Repo.one(query) do
      nil -> {:error, :not_found}
      summary -> {:ok, summary}
    end
  end

  @spec fetch_execution_for_run(String.t(), String.t(), String.t()) ::
          {:ok, StepExecution.t()} | {:error, :not_found}
  def fetch_execution_for_run(user_id, task_run_id, step_execution_id) do
    case Repo.get_by(StepExecution,
           id: step_execution_id,
           task_run_id: task_run_id,
           user_id: user_id
         ) do
      nil -> {:error, :not_found}
      execution -> {:ok, execution}
    end
  end

  @spec list_log_history_for_execution(
          String.t(),
          String.t(),
          String.t(),
          LogHistory.item_cursor() | nil,
          pos_integer(),
          pos_integer(),
          pos_integer()
        ) :: {[log_history_log()], boolean()}
  def list_log_history_for_execution(
        user_id,
        task_run_id,
        step_execution_id,
        cursor,
        limit,
        max_bytes,
        max_entry_bytes
      )
      when is_binary(user_id) and is_binary(task_run_id) and is_binary(step_execution_id) do
    candidates =
      execution_log_history_candidates(user_id, step_execution_id, cursor, limit + 1)

    paginate_candidates(candidates, limit, max_bytes, max_entry_bytes, fn selection ->
      fetch_execution_log_history_entries(
        user_id,
        task_run_id,
        step_execution_id,
        selection.ordered_ids,
        selection.fetch_ids,
        selection.oversized_ids
      )
    end)
  end

  defp execution_log_history_candidates(user_id, step_execution_id, cursor, fetch_limit) do
    SessionLog
    |> where([l], l.user_id == ^user_id and l.step_execution_id == ^step_execution_id)
    |> filter_item_before(cursor)
    |> order_by([l], desc: l.inserted_at, desc: l.id)
    |> limit(^fetch_limit)
    |> select([l], %{
      log_id: l.id,
      content_bytes: fragment("COALESCE(octet_length(?), 0)", l.content)
    })
    |> Repo.all()
  end

  @spec trace_read_stats(String.t(), String.t()) :: trace_read_stats()
  def trace_read_stats(user_id, task_run_id)
      when is_binary(user_id) and is_binary(task_run_id) do
    execution_stats =
      StepExecution
      |> where([e], e.user_id == ^user_id and e.task_run_id == ^task_run_id)
      |> select([e], %{
        execution_count: count(e.id),
        execution_bytes:
          fragment(
            "COALESCE(SUM(COALESCE(octet_length(?), 0) + COALESCE(octet_length(?::text), 0) + COALESCE(octet_length(?::text), 0) + COALESCE(octet_length(?::text), 0)), 0)::bigint",
            e.output,
            e.context,
            e.config,
            e.handoff
          )
      })
      |> Repo.one()

    log_stats =
      StepExecution
      |> where([e], e.user_id == ^user_id and e.task_run_id == ^task_run_id)
      |> join(:inner, [e], log in SessionLog,
        on:
          log.step_execution_id == e.id and log.user_id == ^user_id and
            log.project_id == e.project_id
      )
      |> select([_e, log], %{
        log_count: count(log.id),
        log_bytes: fragment("COALESCE(SUM(octet_length(?)), 0)::bigint", log.content)
      })
      |> Repo.one()

    %{
      execution_count: execution_stats.execution_count,
      execution_bytes: execution_stats.execution_bytes,
      log_count: log_stats.log_count,
      log_bytes: log_stats.log_bytes
    }
  end

  @spec list_log_history_for_run(
          String.t(),
          String.t(),
          LogHistory.cursor() | nil,
          pos_integer(),
          pos_integer(),
          pos_integer()
        ) :: {[log_history_entry()], boolean()}
  def list_log_history_for_run(user_id, task_run_id, cursor, limit, max_bytes, max_entry_bytes)
      when is_binary(user_id) and is_binary(task_run_id) do
    candidates = log_history_candidates(user_id, task_run_id, cursor, limit + 1)

    paginate_candidates(candidates, limit, max_bytes, max_entry_bytes, fn selection ->
      fetch_log_history_entries(
        user_id,
        task_run_id,
        selection.ordered_ids,
        selection.fetch_ids,
        selection.oversized_ids
      )
    end)
  end

  defp paginate_candidates(candidates, limit, max_bytes, max_entry_bytes, fetch_fn) do
    selection = LogHistory.select_page(candidates, limit, max_bytes, max_entry_bytes)

    case selection.ordered_ids do
      [] -> {[], false}
      _ids -> {fetch_fn.(selection), selection.has_more}
    end
  end

  defp log_history_candidates(user_id, task_run_id, cursor, fetch_limit) do
    lateral_logs =
      SessionLog
      |> where(
        [l],
        l.step_execution_id == parent_as(:execution).id and
          l.user_id == ^user_id and
          l.project_id == parent_as(:execution).project_id
      )
      |> filter_lateral_logs_before(cursor)
      |> order_by([l], desc: l.inserted_at, desc: l.id)
      |> limit(^fetch_limit)
      |> select([l], %{
        log_id: l.id,
        log_inserted_at: l.inserted_at,
        content_bytes: fragment("COALESCE(octet_length(?), 0)", l.content)
      })

    StepExecution
    |> from(as: :execution)
    |> where([execution: e], e.user_id == ^user_id and e.task_run_id == ^task_run_id)
    |> filter_executions_at_or_before(cursor)
    |> join(:inner_lateral, [execution: e], l in subquery(lateral_logs), on: true, as: :log)
    |> order_by(
      [execution: e, log: l],
      desc: e.inserted_at,
      desc: e.id,
      desc: l.log_inserted_at,
      desc: l.log_id
    )
    |> limit(^fetch_limit)
    |> select([execution: _e, log: l], %{
      log_id: l.log_id,
      content_bytes: l.content_bytes
    })
    |> Repo.all()
  end

  defp fetch_execution_log_history_entries(
         user_id,
         task_run_id,
         step_execution_id,
         log_ids,
         fetch_ids,
         oversized_ids
       ) do
    SessionLog
    |> where(
      [l],
      l.user_id == ^user_id and l.step_execution_id == ^step_execution_id and l.id in ^log_ids
    )
    |> join(:inner, [l], e in StepExecution,
      on:
        e.id == l.step_execution_id and e.user_id == ^user_id and
          e.task_run_id == ^task_run_id and e.project_id == l.project_id
    )
    |> order_by([l, _e], desc: l.inserted_at, desc: l.id)
    |> select([l, _e], %{
      id: l.id,
      step_execution_id: l.step_execution_id,
      project_id: l.project_id,
      content:
        fragment(
          "CASE WHEN ? = ANY(?) THEN ? ELSE NULL END",
          l.id,
          type(^fetch_ids, {:array, :binary_id}),
          l.content
        ),
      content_bytes: fragment("COALESCE(octet_length(?), 0)", l.content),
      format: l.format,
      logical_key: l.logical_key,
      item_started_at: l.item_started_at,
      inserted_at: l.inserted_at,
      updated_at: l.updated_at
    })
    |> Repo.all()
    |> Enum.map(&put_oversized_flag(&1, oversized_ids))
  end

  defp fetch_log_history_entries(user_id, task_run_id, log_ids, fetch_ids, oversized_ids) do
    SessionLog
    |> where([l], l.user_id == ^user_id and l.id in ^log_ids)
    |> join(:inner, [l], e in StepExecution,
      as: :execution,
      on:
        e.id == l.step_execution_id and e.user_id == ^user_id and
          e.task_run_id == ^task_run_id and e.project_id == l.project_id
    )
    |> StepAttempts.join_run(task_run_id)
    |> order_by([l, e], desc: e.inserted_at, desc: e.id, desc: l.inserted_at, desc: l.id)
    |> select([l, e, attempt: a], %{
      session_log: %{
        id: l.id,
        step_execution_id: l.step_execution_id,
        project_id: l.project_id,
        content:
          fragment(
            "CASE WHEN ? = ANY(?) THEN ? ELSE NULL END",
            l.id,
            type(^fetch_ids, {:array, :binary_id}),
            l.content
          ),
        content_bytes: fragment("COALESCE(octet_length(?), 0)", l.content),
        format: l.format,
        logical_key: l.logical_key,
        item_started_at: l.item_started_at,
        inserted_at: l.inserted_at,
        updated_at: l.updated_at
      },
      step_execution: %{
        id: e.id,
        task_id: e.task_id,
        task_run_id: e.task_run_id,
        workflow_id: e.workflow_id,
        step_id: e.step_id,
        step_name: e.step_name,
        step_type: e.step_type,
        status: e.status,
        model: e.model,
        model_provider: e.model_provider,
        harness: e.harness,
        duration_ms: e.duration_ms,
        conversation_root_execution_id: e.conversation_root_execution_id,
        forked_from_execution_id: e.forked_from_execution_id,
        attempt: a.attempt,
        retry_of_execution_id: a.retry_of_execution_id,
        has_logs: true,
        inserted_at: e.inserted_at,
        updated_at: e.updated_at
      }
    })
    |> Repo.all()
    |> Enum.map(fn entry ->
      %{entry | session_log: put_oversized_flag(entry.session_log, oversized_ids)}
    end)
  end

  defp select_execution_summary(query) do
    select(query, [e, attempt: a], %{
      id: e.id,
      task_id: e.task_id,
      task_run_id: e.task_run_id,
      workflow_id: e.workflow_id,
      step_id: e.step_id,
      step_name: e.step_name,
      step_type: e.step_type,
      status: e.status,
      model: e.model,
      model_provider: e.model_provider,
      harness: e.harness,
      duration_ms: e.duration_ms,
      conversation_root_execution_id: e.conversation_root_execution_id,
      forked_from_execution_id: e.forked_from_execution_id,
      attempt: a.attempt,
      retry_of_execution_id: a.retry_of_execution_id,
      has_logs:
        fragment(
          "EXISTS (SELECT 1 FROM session_logs sl WHERE sl.step_execution_id = ? AND sl.user_id = ? AND sl.project_id = ?)",
          e.id,
          e.user_id,
          e.project_id
        ),
      inserted_at: e.inserted_at,
      updated_at: e.updated_at
    })
  end

  defp put_oversized_flag(log, oversized_ids) do
    Map.put(log, :oversized, MapSet.member?(oversized_ids, log.id))
  end

  defp filter_item_before(query, nil), do: query

  defp filter_item_before(query, %{inserted_at: inserted_at, id: id}) do
    where(
      query,
      [row],
      fragment("(?, ?) < (?, ?)", row.inserted_at, row.id, ^inserted_at, type(^id, :binary_id))
    )
  end

  defp filter_executions_at_or_before(query, nil), do: query

  defp filter_executions_at_or_before(query, %{
         execution_inserted_at: execution_inserted_at,
         execution_id: execution_id
       }) do
    where(
      query,
      [execution: e],
      fragment(
        "(?, ?) <= (?, ?)",
        e.inserted_at,
        e.id,
        ^execution_inserted_at,
        type(^execution_id, :binary_id)
      )
    )
  end

  defp filter_lateral_logs_before(query, nil), do: query

  defp filter_lateral_logs_before(query, %{
         execution_inserted_at: execution_inserted_at,
         execution_id: execution_id,
         log_inserted_at: log_inserted_at,
         log_id: log_id
       }) do
    where(
      query,
      [l],
      fragment(
        "(?, ?) < (?, ?)",
        parent_as(:execution).inserted_at,
        parent_as(:execution).id,
        ^execution_inserted_at,
        type(^execution_id, :binary_id)
      ) or
        fragment(
          "(?, ?) < (?, ?)",
          l.inserted_at,
          l.id,
          ^log_inserted_at,
          type(^log_id, :binary_id)
        )
    )
  end

  @doc """
  Lists up to `limit` run-history entries for a project, most recently
  updated first (`updated_at`, then `id`, descending), strictly after `cursor`
  when one is given.

  Runs of archived tasks are not history. Without `include_completed`, runs of completed tasks and runs that
  finished `completed` or `stopped` are skipped. `search` is a trimmed,
  lowercased query matching a run or task id prefix or a task title substring.
  """
  @spec list_history_for_project(
          String.t(),
          String.t(),
          history_cursor() | nil,
          pos_integer(),
          boolean(),
          String.t() | nil
        ) :: [history_entry()]
  def list_history_for_project(user_id, project_id, cursor, limit, include_completed, search)
      when is_binary(user_id) and is_binary(project_id) and is_integer(limit) and limit > 0 and
             is_boolean(include_completed) do
    user_id
    |> history_query(project_id, search)
    |> history_completion(include_completed)
    |> history_after(cursor)
    |> order_by([tr], desc: tr.updated_at, desc: tr.id)
    |> limit(^limit)
    |> with_checkout()
    |> select([tr, t, w, m], %{
      checkout: m,
      task_run: tr,
      request: map(t, [:pinned_location_id, :placement_requirements]),
      task: %{
        id: t.id,
        title: t.title,
        level: t.level,
        parent_id: t.parent_id,
        workflow_id: t.workflow_id,
        workflow_name: w.name,
        completed_at: t.completed_at
      }
    })
    |> Repo.all()
  end

  @doc """
  Counts the history entries matching `search` that only the completed filter
  hides: finished runs of tasks that are not completed. Runs of completed tasks
  are not counted, matching what completed history adds for open tasks.
  """
  @spec count_hidden_completed_history(String.t(), String.t(), String.t() | nil) ::
          non_neg_integer()
  def count_hidden_completed_history(user_id, project_id, search)
      when is_binary(user_id) and is_binary(project_id) do
    user_id
    |> history_query(project_id, search)
    |> where([tr, t], is_nil(t.completed_at) and tr.status in ^@completed_history_statuses)
    |> select([tr], count(tr.id))
    |> Repo.one()
  end

  # One membership per project/location, so this cannot multiply cursor rows.
  defp with_checkout(query) do
    from [tr, t] in query,
      left_join: m in ProjectLocation,
      on:
        m.user_id == tr.user_id and m.project_id == tr.project_id and
          m.location_id == coalesce(tr.actual_location_id, t.pinned_location_id)
  end

  @spec observation(binary(), binary(), binary()) :: map() | nil
  def observation(user_id, project_id, run_id) do
    TaskRun
    |> join(:inner, [tr], t in Task,
      on: t.id == tr.task_id and t.user_id == tr.user_id and t.project_id == tr.project_id
    )
    |> where([tr], tr.user_id == ^user_id and tr.project_id == ^project_id and tr.id == ^run_id)
    |> with_checkout()
    |> select([tr, t, m], %{
      pinned_location_id: t.pinned_location_id,
      placement_requirements: t.placement_requirements,
      actual_location_id: tr.actual_location_id,
      actual_daemon_id: tr.actual_daemon_id,
      checkout: m
    })
    |> Repo.one()
    |> project_checkout()
  end

  defp project_checkout(%{checkout: %ProjectLocation{} = membership} = observation) do
    %{
      observation
      | checkout:
          Map.take(membership, [
            :location_id,
            :enabled,
            :generation,
            :sequence,
            :reported_at,
            :ready,
            :revision
          ])
    }
  end

  defp project_checkout(observation), do: observation

  defp history_query(user_id, project_id, search) do
    query =
      from(tr in TaskRun,
        join: t in Task,
        on: t.id == tr.task_id and t.user_id == tr.user_id and t.project_id == tr.project_id,
        join: w in Workflow,
        on: w.id == t.workflow_id,
        where: tr.user_id == ^user_id and tr.project_id == ^project_id and t.archived == false
      )

    history_search(query, search)
  end

  defp history_completion(query, true), do: query

  defp history_completion(query, false) do
    where(
      query,
      [tr, t],
      is_nil(t.completed_at) and tr.status not in ^@completed_history_statuses
    )
  end

  defp history_after(query, nil), do: query

  defp history_after(query, %{updated_at: updated_at, id: id}) do
    where(
      query,
      [tr],
      tr.updated_at < ^updated_at or
        (tr.updated_at == ^updated_at and tr.id < type(^id, :binary_id))
    )
  end

  defp history_search(query, search) when search in [nil, ""], do: query

  defp history_search(query, search) when is_binary(search) do
    escaped = escape_like(search)
    prefix = escaped <> "%"
    substring = "%" <> escaped <> "%"

    where(
      query,
      [tr, t],
      fragment("?::text LIKE ?", tr.id, ^prefix) or fragment("?::text LIKE ?", t.id, ^prefix) or
        ilike(t.title, ^substring)
    )
  end

  @spec subtree_execution_summary(String.t(), String.t()) ::
          {:ok, subtree_execution_summary()} | {:error, :not_found}
  def subtree_execution_summary(user_id, task_id)
      when is_binary(user_id) and is_binary(task_id) do
    with {:ok, cast_task_id} <- Ecto.UUID.cast(task_id),
         row when not is_nil(row) <-
           user_id
           |> subtree_execution_summary_query(cast_task_id)
           |> Repo.one() do
      {:ok, format_subtree_execution_summary(row)}
    else
      _ -> {:error, :not_found}
    end
  end

  defp subtree_execution_summary_query(user_id, task_id) do
    subtree =
      Task
      |> where([t], t.id == ^task_id and t.user_id == ^user_id)
      |> TaskHierarchy.descendants_query()
      |> exclude(:select)
      |> exclude(:order_by)
      |> select([t], %{id: t.id, project_id: t.project_id})

    runs_agg =
      from(s in "subtree",
        left_join: tr in TaskRun,
        on: tr.task_id == s.id and tr.user_id == ^user_id and tr.project_id == s.project_id,
        select: %{total_runs: count(tr.id)}
      )

    executions_agg =
      from(s in "subtree",
        left_join: e in StepExecution,
        on: e.task_id == s.id and e.user_id == ^user_id and e.project_id == s.project_id,
        select: %{total_executions: count(e.id)}
      )

    latest_run =
      from(tr in TaskRun,
        join: s in "subtree",
        on: tr.task_id == s.id and tr.user_id == ^user_id and tr.project_id == s.project_id,
        order_by: [desc: tr.updated_at, desc: tr.id],
        limit: 1,
        select: %{task_id: tr.task_id, task_run_id: tr.id}
      )

    summary_query =
      from(root in Task,
        where: root.id == ^task_id and root.user_id == ^user_id,
        join: r in subquery(runs_agg),
        on: true,
        join: e in subquery(executions_agg),
        on: true,
        left_join: latest in subquery(latest_run),
        on: true,
        select: %{
          total_runs: r.total_runs,
          total_executions: e.total_executions,
          latest_run_task_id: latest.task_id,
          latest_run_id: latest.task_run_id
        }
      )

    with_cte(summary_query, "subtree", as: ^subtree)
  end

  defp format_subtree_execution_summary(%{
         total_runs: total_runs,
         total_executions: total_executions,
         latest_run_task_id: latest_task_id,
         latest_run_id: latest_run_id
       }) do
    latest_run =
      if is_binary(latest_task_id) and is_binary(latest_run_id) do
        %{task_id: latest_task_id, task_run_id: latest_run_id}
      end

    %{
      total_runs: total_runs,
      total_executions: total_executions,
      latest_run: latest_run
    }
  end

  defp escape_like(value), do: String.replace(value, ["\\", "%", "_"], &("\\" <> &1))
end
