defmodule Sacrum.Repo.Tasks do
  @moduledoc """
  CRUD operations for tasks, scoped to a project.

  ## Error Contract

  - `insert/2` and `insert/3` return `{:ok, task}` or `{:error, changeset | reason}`, where
    `reason` is a rejected placement request: `:daemon_not_found`, `:invalid_workspace` or
    `:worktree_decision_required`
  - `update/1` returns `{:ok, task}` or `{:error, changeset}`
  - `delete/1` returns `{:ok, task}` or `{:error, changeset | :not_found | :delete_conflict}`
  """

  use Sacrum.GenericRepo, schema: Sacrum.Repo.Schemas.Task

  import Ecto.Query
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Project
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Repo.Schemas.TaskDependency
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.Repo.Schemas.WorkflowStep
  alias Sacrum.Repo.TaskHierarchy
  alias Sacrum.Repo.UuidPrefixResolver
  alias Sacrum.Tasks.Placement

  @spec placement_request(binary(), binary(), binary()) :: map() | nil
  def placement_request(user_id, project_id, task_id) do
    Repo.one(
      from t in Task,
        where: t.user_id == ^user_id and t.project_id == ^project_id and t.id == ^task_id,
        select: map(t, [:pinned_location_id, :placement_requirements])
    )
  end

  @doc "Loads the task associations used to build a prompt context."
  @spec preload_for_rendering(Task.t()) :: Task.t()
  def preload_for_rendering(task) do
    step_ids = from(s in WorkflowStep, select: struct(s, [:id, :workflow_id]))

    Repo.preload(task, [
      :sections,
      :code_refs,
      :current_step,
      workflow: [workflow_steps: step_ids]
    ])
  end

  @doc "Reloads the task and its rendering context, joining the single-valued associations."
  @spec get_for_rendering(binary()) :: {:ok, Task.t()} | {:error, :task_not_found}
  def get_for_rendering(task_id) do
    query = apply_join_preloads(Task, [:current_step, :workflow])

    case Repo.get(query, task_id) do
      nil -> {:error, :task_not_found}
      task -> {:ok, preload_for_rendering(task)}
    end
  end

  @doc """
  Lists tasks with optional filters.

  Options:
    - `:project_id` - filter by project
    - `:user_id` - filter by user
    - `:level` - filter by task level
    - `:priority` - filter by task priority
    - `:parent_id` - filter by parent task (via hierarchy)
    - `:blocked` - when false, exclude tasks with incomplete dependencies
    - `:search` - text search on title, description, or UUID prefix
    - `:status` - compatibility filter over persisted task status. New derivations
      write `"ready"` or `"done"`; use TaskRun queries for active run lifecycle.
    - `:step_id` - filter by workflow step ID
    - `:tags` - filter by tags (any match)
    - `:root_only` - when true, exclude tasks that have a parent
    - `:workflow_id` - filter by assigned workflow
    - `:archived` - when false (default), exclude archived tasks; when true, include all tasks
  """
  @spec list_tasks(keyword()) :: [Task.t()]
  def list_tasks(opts) do
    Task
    |> apply_filters(opts)
    |> apply_task_preloads(opts)
    |> order_by([t], asc: t.inserted_at)
    |> Repo.all()
    |> Enum.map(&Task.with_legacy_worktree/1)
  end

  @doc """
  Returns tasks that are not completed and have no
  incomplete blockers for a project.
  """
  @spec ready(String.t(), String.t()) :: [Task.t()]
  def ready(project_id, user_id) do
    list_tasks(
      conditions: [
        project_id: project_id,
        user_id: user_id,
        blocked: false,
        completed: false
      ]
    )
  end

  defp apply_task_preloads(query, opts) do
    preloads = Keyword.get(opts, :preloads, [])
    apply_join_preloads(query, preloads)
  end

  defp apply_join_preloads(query, []), do: query

  defp apply_join_preloads(query, preloads) do
    Enum.reduce(preloads, query, fn assoc, q ->
      q
      |> join(:left, [t], a in assoc(t, ^assoc), as: ^assoc)
      |> preload([{^assoc, a}], [{^assoc, a}])
    end)
  end

  defp apply_filters(query, opts) do
    opts
    |> Keyword.get(:conditions)
    |> Enum.reduce(query, fn {key, value}, acc -> apply_filter(acc, key, value) end)
  end

  defp apply_filter(query, :user_id, nil), do: query

  defp apply_filter(query, :user_id, user_id) do
    where(query, [t], t.user_id == ^user_id)
  end

  defp apply_filter(query, :project_id, nil), do: query

  defp apply_filter(query, :project_id, project_id) do
    where(query, [t], t.project_id == ^project_id)
  end

  defp apply_filter(query, :level, nil), do: query

  defp apply_filter(query, :level, level) do
    where(query, [t], t.level == ^level)
  end

  defp apply_filter(query, :priority, nil), do: query

  defp apply_filter(query, :priority, priority) do
    where(query, [t], t.priority == ^priority)
  end

  defp apply_filter(query, :parent_id, nil), do: query

  defp apply_filter(query, :parent_id, parent_id) do
    where(query, [t], t.parent_id == ^parent_id)
  end

  defp apply_filter(query, :completed, nil), do: query

  defp apply_filter(query, :completed, false) do
    where(query, [t], is_nil(t.completed_at))
  end

  defp apply_filter(query, :completed, true) do
    where(query, [t], not is_nil(t.completed_at))
  end

  defp apply_filter(query, :blocked, nil), do: query

  defp apply_filter(query, :blocked, false) do
    # Exclude tasks that have incomplete (non-completed) dependencies
    from(t in query,
      where:
        t.id not in subquery(
          from(d in TaskDependency,
            join: dep in Task,
            on: dep.id == d.depends_on_id,
            where: is_nil(dep.completed_at),
            select: d.task_id,
            distinct: true
          )
        )
    )
  end

  defp apply_filter(query, :blocked, _), do: query

  defp apply_filter(query, :search, nil), do: query

  defp apply_filter(query, :search, term) do
    pattern = "%#{term}%"
    text_search = dynamic([t], ilike(t.title, ^pattern) or ilike(t.description, ^pattern))

    where(query, ^search_filter(term, text_search))
  end

  defp apply_filter(query, :status, nil), do: query

  defp apply_filter(query, :status, status) when is_binary(status) do
    where(query, [t], t.status == ^status)
  end

  defp apply_filter(query, :step_id, nil), do: query

  defp apply_filter(query, :step_id, step_id) do
    where(query, [t], t.current_step_id == ^step_id)
  end

  defp apply_filter(query, :tags, nil), do: query

  defp apply_filter(query, :tags, tags) when is_list(tags) do
    where(query, [t], fragment("? && ?", t.tags, ^tags))
  end

  defp apply_filter(query, :root_only, nil), do: query
  defp apply_filter(query, :root_only, false), do: query

  defp apply_filter(query, :root_only, true) do
    where(query, [t], is_nil(t.parent_id))
  end

  defp apply_filter(query, :workflow_id, nil), do: query

  defp apply_filter(query, :workflow_id, workflow_id) do
    where(query, [t], t.workflow_id == ^workflow_id)
  end

  defp apply_filter(query, :workspace_daemon_id, nil), do: query

  defp apply_filter(query, :workspace_daemon_id, daemon_id) do
    where(query, [t], t.workspace_daemon_id == ^daemon_id)
  end

  defp apply_filter(query, :archived, nil), do: query

  defp apply_filter(query, :archived, false) do
    where(query, [t], t.archived == false)
  end

  defp apply_filter(query, :archived, true), do: query

  defp search_filter(term, text_search) do
    case Ecto.UUID.cast(term) do
      {:ok, uuid} ->
        dynamic([t], ^text_search or t.id == ^uuid)

      :error ->
        search_prefix_filter(term, text_search)
    end
  end

  defp search_prefix_filter(term, text_search) do
    if uuid_prefix_search_term?(term) do
      prefix_length = String.length(term)
      normalized_prefix = String.downcase(term)

      dynamic(
        [t],
        ^text_search or
          fragment("left(?::text, ?)", t.id, ^prefix_length) == ^normalized_prefix
      )
    else
      text_search
    end
  end

  defp uuid_prefix_search_term?(term) when is_binary(term) do
    Regex.match?(
      ~r/\A[0-9a-f]{1,8}(-[0-9a-f]{0,4}(-[0-9a-f]{0,4}(-[0-9a-f]{0,4}(-[0-9a-f]{0,12})?)?)?)?\z/i,
      term
    )
  end

  @spec find_by_uuid_prefix(String.t(), String.t(), String.t()) ::
          {:ok, Task.t()}
          | {:error, :not_found | :invalid_prefix}
          | {:error, {:ambiguous, [String.t()]}}
  def find_by_uuid_prefix(prefix, project_id, user_id) do
    query =
      from(t in Task,
        where: t.project_id == ^project_id and t.user_id == ^user_id
      )

    case UuidPrefixResolver.find_by_prefix(query, prefix, preloads: [:sections, :parent]) do
      {:ok, %Task{} = task} -> {:ok, Task.with_legacy_worktree(task)}
      error -> error
    end
  end

  @doc """
  Finds a task by its readable key (`VTB-12`) within a user's project.

  The prefix is matched case-insensitively against the project's
  `key_prefix`; prefixes are not unique across projects, so the project is
  always part of the lookup.
  """
  @spec find_by_key(String.t(), String.t(), String.t()) ::
          {:ok, Task.t()} | {:error, :not_found | :invalid_key}
  def find_by_key(key, project_id, user_id) when is_binary(key) do
    case Regex.run(~r/\A([A-Za-z][A-Za-z0-9]{0,9})-([1-9][0-9]{0,8})\z/, String.trim(key)) do
      [_key, prefix, number] ->
        query =
          from(t in Task,
            join: p in Project,
            on: p.id == t.project_id and p.user_id == t.user_id,
            where:
              t.project_id == ^project_id and t.user_id == ^user_id and
                t.number == ^String.to_integer(number) and
                p.key_prefix == ^String.upcase(prefix),
            preload: [:sections, :parent]
          )

        case Repo.one(query) do
          %Task{} = task -> {:ok, Task.with_legacy_worktree(task)}
          nil -> {:error, :not_found}
        end

      nil ->
        {:error, :invalid_key}
    end
  end

  @spec insert(Project.t(), map()) ::
          {:ok, Task.t()} | {:error, Ecto.Changeset.t() | atom()}
  def insert(%Project{id: project_id, user_id: user_id}, attrs) when is_binary(user_id) do
    insert(project_id, user_id, attrs)
  end

  def insert(%Project{id: project_id}, attrs) do
    insert(project_id, attrs)
  end

  @spec insert(String.t(), map()) ::
          {:ok, Task.t()} | {:error, Ecto.Changeset.t() | atom()}
  def insert(project_id, attrs) when is_binary(project_id) and is_map(attrs) do
    do_insert(%Task{project_id: project_id}, project_id, nil, attrs)
  end

  defoverridable insert: 2

  @spec insert(String.t(), String.t(), map()) ::
          {:ok, Task.t()} | {:error, Ecto.Changeset.t() | atom()}
  def insert(project_id, user_id, attrs) when is_binary(project_id) and is_binary(user_id) do
    do_insert(%Task{project_id: project_id, user_id: user_id}, project_id, user_id, attrs)
  end

  defp do_insert(%Task{} = task, project_id, user_id, attrs) do
    with :ok <- Placement.validate_request(task, attrs),
         :ok <- validate_workspace_owner(user_id, attrs),
         {:ok, prepared_attrs} <- prepare_workflow_attrs(attrs, project_id, user_id) do
      case task |> Task.create_changeset(prepared_attrs) |> insert() do
        {:ok, task} ->
          {:ok, Repo.preload(task, :sections, force: true)}

        error ->
          error
      end
    end
  end

  @doc false
  @spec get(Ecto.UUID.t()) :: {:ok, Task.t()} | {:error, :not_found}
  def get(id), do: get(id, [])

  @doc false
  @spec get(Ecto.UUID.t(), keyword()) :: {:ok, Task.t()} | {:error, :not_found}
  def get(id, opts) do
    case super(id, opts) do
      {:ok, %Task{} = task} -> {:ok, Task.with_legacy_worktree(task)}
      error -> error
    end
  end

  @doc false
  @spec get_by(keyword()) :: {:ok, Task.t()} | {:error, :not_found}
  def get_by(opts) do
    case super(opts) do
      {:ok, %Task{} = task} -> {:ok, Task.with_legacy_worktree(task)}
      error -> error
    end
  end

  @doc false
  @spec get!(Ecto.UUID.t()) :: Task.t()
  def get!(id), do: Task.with_legacy_worktree(super(id))

  @doc false
  @spec all() :: [Task.t()]
  def all, do: Enum.map(super(), &Task.with_legacy_worktree/1)

  @doc false
  @spec all(keyword() | term()) :: [Task.t()]
  def all(opts_or_queryable) do
    records = super(opts_or_queryable)
    Enum.map(records, &Task.with_legacy_worktree/1)
  end

  @doc false
  @spec insert(Ecto.Changeset.t()) :: {:ok, Task.t()} | {:error, Ecto.Changeset.t()}
  def insert(%Ecto.Changeset{} = changeset) do
    case write_with_parent_check(
           changeset,
           Ecto.Changeset.get_field(changeset, :parent_id),
           &Repo.insert/1
         ) do
      {:ok, %Task{} = task} -> {:ok, Task.with_legacy_worktree(task)}
      error -> error
    end
  end

  @doc false
  @spec update(Ecto.Changeset.t()) :: {:ok, Task.t()} | {:error, Ecto.Changeset.t()}
  def update(%Ecto.Changeset{} = changeset) do
    case write_with_parent_check(
           changeset,
           Ecto.Changeset.get_change(changeset, :parent_id),
           &Repo.update/1
         ) do
      {:ok, %Task{} = task} -> {:ok, Task.with_legacy_worktree(task)}
      error -> error
    end
  end

  defp write_with_parent_check(%Ecto.Changeset{valid?: true} = changeset, parent_id, write)
       when is_binary(parent_id) do
    Repo.transact(fn ->
      :ok =
        TaskHierarchy.lock_parent_assignments(Ecto.Changeset.get_field(changeset, :project_id))

      changeset |> TaskHierarchy.validate_parent(parent_id) |> write.()
    end)
  end

  defp write_with_parent_check(changeset, _parent_id, write), do: write.(changeset)

  defp prepare_workflow_attrs(attrs, project_id, user_id) do
    case Map.fetch(attrs, :workflow_id) do
      :error ->
        {:ok, assign_default_workflow_attrs(attrs, project_id)}

      {:ok, workflow_id} ->
        seed_provided_workflow(attrs, project_id, user_id, workflow_id)
    end
  end

  defp seed_provided_workflow(attrs, project_id, user_id, workflow_id) do
    conditions = [id: workflow_id, project_id: project_id]

    conditions =
      if is_nil(user_id), do: conditions, else: Keyword.put(conditions, :user_id, user_id)

    case Repo.get_by(Sacrum.Repo.Schemas.Workflow, conditions) do
      nil ->
        changeset =
          %Task{}
          |> Ecto.Changeset.change()
          |> Ecto.Changeset.add_error(:workflow_id, "does not exist in this project")

        {:error, changeset}

      workflow ->
        step = resolve_initial_step(workflow)
        {:ok, Map.put_new(attrs, :current_step_id, step.id)}
    end
  end

  @doc """
  Assigns the project's default workflow and its initial step into `attrs`
  unless `:workflow_id` / `"workflow_id"` is already provided. If no default
  workflow exists, returns attrs unchanged so the NOT NULL constraint surfaces
  the error at insert time.
  """
  @spec assign_default_workflow_attrs(map(), String.t()) :: map()
  def assign_default_workflow_attrs(attrs, project_id)
      when not is_map_key(attrs, :workflow_id) and not is_map_key(attrs, "workflow_id") do
    case find_default_workflow(project_id) do
      nil ->
        attrs

      workflow ->
        step = resolve_initial_step(workflow)

        attrs
        |> Map.put(:workflow_id, workflow.id)
        |> Map.put(:current_step_id, step.id)
    end
  end

  def assign_default_workflow_attrs(attrs, _project_id), do: attrs

  defp validate_workspace_owner(user_id, attrs) do
    workspace = Map.get(attrs, :workspace)

    case Placement.validate_workspace_owner(user_id, workspace) do
      {:ok, _daemon} -> :ok
      {:error, reason} -> invalid_workspace_changeset(reason)
    end
  end

  defp invalid_workspace_changeset(reason) do
    message =
      case reason do
        :daemon_not_found -> "daemon not found"
        :daemon_not_enrolled -> "daemon is not enrolled"
        :invalid_workspace -> "is invalid"
      end

    changeset = Ecto.Changeset.change(%Task{})
    {:error, Ecto.Changeset.add_error(changeset, :workspace, message)}
  end

  defp find_default_workflow(project_id) do
    Repo.one(
      from(w in Sacrum.Repo.Schemas.Workflow,
        where: w.project_id == ^project_id and w.is_default == true,
        limit: 1
      )
    )
  end

  defp resolve_initial_step(%{initial_step_id: step_id}) when not is_nil(step_id) do
    Repo.get!(Sacrum.Repo.Schemas.WorkflowStep, step_id)
  end

  defp resolve_initial_step(workflow) do
    Repo.one!(
      from(s in Sacrum.Repo.Schemas.WorkflowStep,
        where: s.workflow_id == ^workflow.id,
        order_by: s.step_order,
        limit: 1
      )
    )
  end

  @dialyzer {:no_opaque, delete: 2}
  @spec delete(Task.t(), keyword()) ::
          {:ok, Task.t()} | {:error, Ecto.Changeset.t() | :not_found | :delete_conflict}
  def delete(%Task{} = task, opts \\ []) do
    cascade = Keyword.get(opts, :cascade, true)

    multi =
      Ecto.Multi.run(Ecto.Multi.new(), :tasks, fn _repo, _changes ->
        lock_delete_scope(task, cascade)
      end)

    multi =
      if cascade do
        multi
      else
        Ecto.Multi.update_all(
          multi,
          :detach_children,
          from(t in Task, where: t.parent_id == ^task.id),
          set: [parent_id: nil]
        )
      end

    # Remove owned history while all task owners still exist. Nested task
    # cascades plus lineage SET NULL updates can otherwise recheck a history
    # row's task FK after its owner has already been deleted.
    multi =
      multi
      |> Ecto.Multi.delete_all(:executions, fn %{tasks: tasks} ->
        task_ids = Enum.map(tasks, & &1.id)
        from(e in StepExecution, where: e.task_id in ^task_ids)
      end)
      |> Ecto.Multi.delete_all(:runs, fn %{tasks: tasks} ->
        task_ids = Enum.map(tasks, & &1.id)
        from(r in TaskRun, where: r.task_id in ^task_ids)
      end)
      |> Ecto.Multi.delete(:task, task)

    case Repo.transaction(multi) do
      {:ok, %{task: deleted_task}} -> {:ok, deleted_task}
      {:error, _operation, reason, _changes} -> {:error, reason}
    end
  rescue
    error in Ecto.ConstraintError ->
      if error.type == :foreign_key,
        do: {:error, :delete_conflict},
        else: reraise(error, __STACKTRACE__)

    error in Postgrex.Error ->
      case error.postgres do
        %{code: code} when code in [:foreign_key_violation, :restrict_violation] ->
          {:error, :delete_conflict}

        _other ->
          reraise(error, __STACKTRACE__)
      end
  end

  @doc "Locks the task deletion scope. The caller must hold a transaction."
  @spec lock_delete_scope(Task.t(), boolean()) :: {:ok, [Task.t()]} | {:error, :not_found}
  def lock_delete_scope(%Task{} = task, cascade) do
    query =
      from(t in Task,
        where:
          t.id == ^task.id and t.project_id == ^task.project_id and t.user_id == ^task.user_id,
        lock: "FOR UPDATE"
      )

    case Repo.one(query) do
      nil ->
        {:error, :not_found}

      locked_task ->
        tasks =
          if cascade, do: lock_descendants([locked_task], [locked_task]), else: [locked_task]

        {:ok, tasks}
    end
  end

  @spec lock_descendants([Task.t()], [Task.t()]) :: [Task.t()]
  defp lock_descendants([], tasks), do: tasks

  defp lock_descendants(parents, tasks) do
    parent_ids = Enum.map(parents, & &1.id)

    # Lock each level before reading the next: parent locks prevent new child
    # references while the deletion scope and active-run check are established.
    children =
      Repo.all(
        from(t in Task,
          where: t.parent_id in ^parent_ids,
          order_by: t.id,
          lock: "FOR UPDATE"
        )
      )

    lock_descendants(children, tasks ++ children)
  end
end
