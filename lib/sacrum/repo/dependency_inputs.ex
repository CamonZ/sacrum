defmodule Sacrum.Repo.DependencyInputs do
  @moduledoc """
  What a task needs from its completed blockers, and where their work was done.

  A `source` dependency needs the blocker's commits or the machine that holds
  them, an `artifact` dependency needs a named artifact, and a `control`
  dependency needs neither. Commits and artifacts are looked up in the blocker's
  project, which can differ from the dependent's.
  """
  import Ecto.Query
  alias Sacrum.Repo
  alias Sacrum.Repo.{Artifacts, TaskHierarchy, TaskRuns}
  alias Sacrum.Repo.Schemas.{Daemon, StepExecution, Task, TaskDependency, TaskRun}
  alias Sacrum.TaskRuns.Evidence

  @typedoc "Where a task of the blocker last worked. Nil values mean that it is not known."
  @type producer :: %{daemon_id: binary() | nil, location_id: binary() | nil}

  @type input ::
          {:published, blocker_id :: binary(), project_id :: binary(),
           revisions :: [String.t(), ...]}
          | {:local, blocker_id :: binary(), [producer(), ...]}
          | {:missing_artifact, blocker_id :: binary(), name :: String.t()}

  @doc """
  Inputs to check before a task's first work in its current run.

  Empty once a daemon has accepted work of the run, which then has its inputs.
  Root affinity already decides where a whole tree works, so only distributed
  trees need to locate source.
  """
  @spec pending(Task.t()) :: [input()]
  def pending(%Task{} = task) do
    {run_id, distributed?} = TaskRuns.active_tree(task)
    artifacts = artifact_dependencies(task)
    sources = if distributed?, do: source_dependencies(task), else: []

    if (artifacts == [] and sources == []) or work_accepted?(run_id),
      do: [],
      else: missing_artifacts(artifacts, task) ++ Enum.flat_map(sources, &source/1)
  end

  # Artifacts are readable everywhere, so an ancestor's were checked when it was admitted.
  defp artifact_dependencies(task) do
    Repo.all(
      from d in declared(task),
        where: d.task_id == ^task.id and d.input == :artifact,
        order_by: [d.inserted_at, d.id],
        select: {d.depends_on_id, d.depends_on_project_id, d.artifact_name}
    )
  end

  # Includes dependencies of ancestors, because a ticket can be placed away from its
  # epic. Incomplete blockers are left to the dependency check.
  defp source_dependencies(task) do
    Repo.all(
      from d in declared(task),
        join: a in subquery(TaskHierarchy.ancestor_ids_query(task.id, task.project_id)),
        on: a.id == d.task_id,
        join: blocker in Task,
        on: blocker.id == d.depends_on_id,
        where: d.input == :source and not is_nil(blocker.completed_at),
        group_by: blocker.id,
        order_by: [blocker.inserted_at, blocker.id],
        select: {blocker.id, blocker.project_id, blocker.published_revisions}
    )
  end

  defp declared(task) do
    from d in TaskDependency,
      where: d.user_id == ^task.user_id and d.project_id == ^task.project_id
  end

  defp missing_artifacts(dependencies, task) do
    for {blocker_id, project_id, name} <- dependencies,
        {:error, :not_found} <- [
          Artifacts.get_for_subject_by_logical_name(
            task.user_id,
            project_id,
            "task",
            blocker_id,
            name
          )
        ],
        do: {:missing_artifact, blocker_id, name}
  end

  defp source({blocker_id, project_id, [_ | _] = revisions}),
    do: [{:published, blocker_id, project_id, revisions}]

  defp source({blocker_id, _project_id, []}) do
    case producers(blocker_id) do
      [] -> []
      producers -> [{:local, blocker_id, producers}]
    end
  end

  # The latest daemon work of the blocker and of every descendant, since tickets
  # of an epic can work on different machines. Runs older than recorded identities
  # fall back to the workspace.
  defp producers(blocker_id) do
    tree =
      Task
      |> where(id: ^blocker_id)
      |> TaskHierarchy.descendants_query()
      |> exclude(:order_by)
      |> exclude(:select)
      |> select([t], %{id: t.id, daemon_id: t.workspace_daemon_id})

    latest =
      from e in daemon_work(),
        join: t in subquery(tree),
        on: t.id == e.task_id,
        left_join: r in TaskRun,
        on: r.id == e.task_run_id,
        left_join: d in Daemon,
        on: d.id == coalesce(r.actual_daemon_id, t.daemon_id),
        distinct: e.task_id,
        order_by: [e.task_id, desc: e.inserted_at, desc: e.id],
        select: %{
          daemon_id: coalesce(r.actual_daemon_id, t.daemon_id),
          location_id: coalesce(r.actual_location_id, d.location_id)
        }

    latest |> Repo.all() |> Enum.uniq()
  end

  defp work_accepted?(nil), do: false

  defp work_accepted?(run_id),
    do: Repo.exists?(from e in daemon_work(), where: e.task_run_id == ^run_id)

  # A daemon never accepted an execution that is still started or could not be
  # delivered, so it has produced nothing.
  defp daemon_work do
    from e in StepExecution,
      where:
        e.step_type in ^Evidence.daemon_types() and e.status != "started" and
          not e.delivery_failed
  end

  @doc """
  Published commits of each project that unfinished dependents in any project need,
  latest completed blocker first.
  """
  @spec required_revisions(binary(), [binary()]) :: %{binary() => [String.t()]}
  def required_revisions(user_id, project_ids) do
    query =
      from d in TaskDependency,
        join: blocker in Task,
        on: blocker.id == d.depends_on_id,
        join: dependent in Task,
        on: dependent.id == d.task_id,
        where: d.user_id == ^user_id and d.input == :source,
        where: d.depends_on_project_id in ^project_ids,
        where: not is_nil(blocker.completed_at) and is_nil(dependent.completed_at),
        where: blocker.published_revisions != ^[],
        order_by: [desc: blocker.completed_at, asc: blocker.id],
        select: {d.depends_on_project_id, blocker.published_revisions}

    query
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {project_id, revisions} ->
      {project_id, revisions |> List.flatten() |> Enum.uniq()}
    end)
  end

  @doc "The declared dependencies of each task, oldest first."
  @spec by_task(binary(), [binary()]) :: %{binary() => [TaskDependency.t()]}
  def by_task(user_id, task_ids) do
    dependencies =
      from d in TaskDependency,
        where: d.user_id == ^user_id and d.task_id in ^task_ids,
        order_by: [d.inserted_at, d.id]

    Enum.group_by(Repo.all(dependencies), & &1.task_id)
  end

  @doc "Changes what a dependency needs. A waiting run uses it at its next check."
  @spec put_input(binary(), binary(), binary(), map()) ::
          {:ok, TaskDependency.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def put_input(user_id, task_id, depends_on_id, attrs) do
    case Repo.get_by(TaskDependency,
           user_id: user_id,
           task_id: task_id,
           depends_on_id: depends_on_id
         ) do
      nil -> {:error, :not_found}
      dependency -> dependency |> TaskDependency.input_changeset(attrs) |> Repo.update()
    end
  end

  @doc "Replaces the commits a task published. The row lock orders this against a new run."
  @spec publish(binary(), binary(), [String.t()]) ::
          {:ok, Task.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def publish(user_id, task_id, revisions) do
    Repo.transact(fn ->
      query = from t in Task, where: t.id == ^task_id and t.user_id == ^user_id

      case Repo.one(lock(query, "FOR UPDATE")) do
        nil -> {:error, :not_found}
        task -> task |> Task.publication_changeset(revisions) |> Repo.update()
      end
    end)
  end
end
