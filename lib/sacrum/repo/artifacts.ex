defmodule Sacrum.Repo.Artifacts do
  @moduledoc """
  Database operations for project-scoped artifacts.
  """

  use Sacrum.GenericRepo, schema: Sacrum.Repo.Schemas.Artifact

  import Ecto.Query

  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Artifact
  alias Sacrum.Repo.Schemas.ArtifactLink
  alias Sacrum.Repo.Schemas.ArtifactRevision
  alias Sacrum.Repo.Schemas.Project
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Repo.Schemas.Task

  defguardp is_user_project_scope(user_id, project_id)
            when is_binary(user_id) and is_binary(project_id)

  defguardp is_attrs(attrs) when is_map(attrs)

  @spec get_in_scope(String.t(), String.t()) :: {:ok, Artifact.t()} | {:error, :not_found}
  def get_in_scope(user_id, artifact_id)
      when is_binary(user_id) and is_binary(artifact_id) do
    user_id
    |> artifact_in_scope_query(artifact_id)
    |> fetch_one()
  end

  @spec get_in_scope_for_update(String.t(), String.t()) ::
          {:ok, Artifact.t()} | {:error, :not_found}
  def get_in_scope_for_update(user_id, artifact_id)
      when is_binary(user_id) and is_binary(artifact_id) do
    user_id
    |> artifact_in_scope_query(artifact_id)
    |> lock("FOR UPDATE")
    |> fetch_one()
  end

  @spec insert(String.t(), String.t(), map(), Ecto.UUID.t() | nil) ::
          {:ok, Artifact.t()} | {:error, Ecto.Changeset.t()} | {:error, :not_found}
  def insert(user_id, project_id, attrs \\ %{}, producing_execution_id \\ nil)
      when is_user_project_scope(user_id, project_id) and is_attrs(attrs) do
    if project_exists?(user_id, project_id) do
      %Artifact{
        user_id: user_id,
        project_id: project_id,
        producing_execution_id: producing_execution_id
      }
      |> Artifact.create_changeset(attrs)
      |> Repo.insert()
    else
      {:error, :not_found}
    end
  end

  @doc """
  Replaces an artifact's file content, archiving the version it supersedes.

  The current row is locked and reloaded, so concurrent writes each supersede
  the version committed before them. An execution contributes at most one
  revision per artifact: replaying it returns the current version unchanged. A
  write without a known execution is skipped when it changes nothing.
  """
  @spec update(Artifact.t(), map(), Ecto.UUID.t() | nil) ::
          {:ok, Artifact.t()} | {:error, Ecto.Changeset.t() | :not_found}
  def update(%Artifact{} = artifact, attrs, producing_execution_id \\ nil)
      when is_attrs(attrs) do
    Repo.transact(fn ->
      with {:ok, current} <- get_in_scope_for_update(artifact.user_id, artifact.id) do
        current
        |> Artifact.update_changeset(attrs)
        |> write_revision(producing_execution_id)
      end
    end)
  end

  defp write_revision(changeset, producing_execution_id) do
    if recorded?(changeset, producing_execution_id),
      do: {:ok, changeset.data},
      else: supersede(changeset, producing_execution_id)
  end

  defp recorded?(changeset, nil), do: changeset.valid? and changeset.changes == %{}

  defp recorded?(%{data: %{producing_execution_id: id}}, id), do: true

  defp recorded?(%{data: artifact}, execution_id) do
    ArtifactRevision
    |> where([r], r.artifact_id == ^artifact.id and r.producing_execution_id == ^execution_id)
    |> Repo.exists?()
  end

  defp supersede(%{data: current} = changeset, producing_execution_id) do
    with {:ok, updated} <-
           changeset |> Artifact.put_next_revision(producing_execution_id) |> Repo.update(),
         {:ok, _archived} <- Repo.insert(revision_of(current)) do
      {:ok, updated}
    end
  end

  defp revision_of(artifact) do
    %ArtifactRevision{
      artifact_id: artifact.id,
      revision: artifact.revision,
      filename: artifact.filename,
      body: artifact.body,
      producing_execution_id: artifact.producing_execution_id,
      written_at: artifact.updated_at
    }
  end

  @doc "Lists an artifact's current and superseded versions, newest first, in one snapshot."
  @spec list_revisions(String.t(), String.t()) :: [ArtifactRevision.t()]
  def list_revisions(user_id, artifact_id)
      when is_binary(user_id) and is_binary(artifact_id) do
    user_id
    |> artifact_in_scope_query(artifact_id)
    |> versions()
    |> order_by([r], desc: r.revision)
    |> Repo.all()
    |> Enum.map(&struct!(ArtifactRevision, &1))
  end

  @spec fetch_revision(String.t(), String.t(), integer()) ::
          {:ok, ArtifactRevision.t()} | {:error, :not_found}
  def fetch_revision(user_id, artifact_id, revision)
      when is_binary(user_id) and is_binary(artifact_id) and is_integer(revision) do
    query =
      user_id
      |> artifact_in_scope_query(artifact_id)
      |> versions()
      |> where([r], r.revision == ^revision)

    with {:ok, version} <- fetch_one(query), do: {:ok, struct!(ArtifactRevision, version)}
  end

  @doc "Lists the versions an execution produced, without bodies, oldest first."
  @spec list_produced(StepExecution.t()) :: [ArtifactRevision.t()]
  def list_produced(%StepExecution{} = execution) do
    Artifact
    |> where_in_scope(execution.user_id, execution.project_id)
    |> versions()
    |> where([r], r.producing_execution_id == ^execution.id)
    |> order_by([r], asc: r.written_at, asc: r.artifact_id)
    |> select([r], %{
      artifact_id: type(r.artifact_id, :binary_id),
      revision: r.revision,
      filename: r.filename,
      written_at: type(r.written_at, :utc_datetime_usec)
    })
    |> Repo.all()
    |> Enum.map(&struct!(ArtifactRevision, &1))
  end

  # The current and superseded versions of the given artifacts.
  defp versions(scoped) do
    current =
      select(scoped, [a], %{
        artifact_id: a.id,
        revision: a.revision,
        filename: a.filename,
        body: a.body,
        producing_execution_id: a.producing_execution_id,
        written_at: a.updated_at
      })

    superseded =
      scoped
      |> join(:inner, [a], r in ArtifactRevision, on: r.artifact_id == a.id)
      |> select([_a, r], %{
        artifact_id: r.artifact_id,
        revision: r.revision,
        filename: r.filename,
        body: r.body,
        producing_execution_id: r.producing_execution_id,
        written_at: r.written_at
      })

    current |> union_all(^superseded) |> subquery()
  end

  @spec list_for_project(String.t(), String.t()) :: [Artifact.t()]
  def list_for_project(user_id, project_id)
      when is_user_project_scope(user_id, project_id) do
    Artifact
    |> where_in_scope(user_id, project_id)
    |> apply_artifact_order()
    |> Repo.all()
  end

  @spec list_for_subject(String.t(), String.t(), String.t(), String.t()) :: [
          Artifact.t()
        ]
  def list_for_subject(user_id, project_id, subject_type, subject_id)
      when is_user_project_scope(user_id, project_id) and is_binary(subject_type) and
             is_binary(subject_id) do
    user_id
    |> subject_artifacts_query(project_id, subject_type, subject_id)
    |> select_link_fields()
    |> distinct(true)
    |> apply_artifact_order()
    |> Repo.all()
  end

  @spec list_identities_for_subject(String.t(), String.t(), String.t(), String.t()) :: [map()]
  def list_identities_for_subject(user_id, project_id, subject_type, subject_id)
      when is_user_project_scope(user_id, project_id) and is_binary(subject_type) and
             is_binary(subject_id) do
    query = subject_artifacts_query(user_id, project_id, subject_type, subject_id)

    query
    |> where([_artifact, link], not is_nil(link.logical_name))
    |> select([artifact, link], %{
      id: artifact.id,
      logical_name: link.logical_name
    })
    |> apply_artifact_order()
    |> Repo.all()
  end

  @doc "Projects named identities for all prompt namespaces in a single scoped query."
  @spec list_prompt_identities(String.t(), String.t(), String.t(), String.t() | nil, [String.t()]) ::
          [map()]
  def list_prompt_identities(user_id, project_id, task_id, run_id, execution_ids) do
    base =
      dynamic(
        [_, link],
        (link.subject_type == "project" and link.subject_id == ^project_id) or
          (link.subject_type == "task" and link.subject_id == ^task_id)
      )

    subjects = include_run(base, run_id)
    subjects = include_executions(subjects, user_id, project_id, task_id, run_id, execution_ids)

    user_id
    |> scoped_links(project_id)
    |> where(^subjects)
    |> where([_, link], not is_nil(link.logical_name))
    |> select([artifact, link], %{
      id: artifact.id,
      logical_name: link.logical_name,
      subject_type: link.subject_type,
      subject_id: link.subject_id
    })
    |> Repo.all()
  end

  defp include_run(subjects, nil), do: subjects

  defp include_run(subjects, id),
    do:
      dynamic(
        [_, link],
        ^subjects or (link.subject_type == "task_run" and link.subject_id == ^id)
      )

  defp include_executions(subjects, _, _, _, run_id, ids) when is_nil(run_id) or ids == [],
    do: subjects

  defp include_executions(subjects, user_id, project_id, task_id, run_id, ids) do
    executions =
      from e in StepExecution,
        where:
          e.id in ^ids and e.user_id == ^user_id and e.project_id == ^project_id and
            e.task_id == ^task_id and e.task_run_id == ^run_id,
        select: e.id

    dynamic(
      [_, link],
      ^subjects or
        (link.subject_type == "step_execution" and link.subject_id in subquery(executions))
    )
  end

  @spec get_presentation(String.t(), String.t(), String.t()) ::
          {:ok, Artifact.t()} | {:error, :not_found}
  def get_presentation(user_id, project_id, artifact_id)
      when is_user_project_scope(user_id, project_id) and is_binary(artifact_id) do
    user_id
    |> scoped_links(project_id)
    |> join(:left, [_artifact, link], task in Task,
      on:
        link.subject_type == "task" and task.id == link.subject_id and
          task.user_id == ^user_id and task.project_id == ^project_id
    )
    |> where([artifact, _link, _task], artifact.id == ^artifact_id)
    |> where(
      [_artifact, link, task],
      (link.subject_type == "project" and link.subject_id == ^project_id) or
        (link.subject_type == "task" and not is_nil(task.id))
    )
    |> order_by([_artifact, link, _task],
      desc: link.subject_type == "project",
      asc: link.subject_id,
      desc: link.inserted_at,
      desc: link.id
    )
    |> limit(1)
    |> select_link_fields()
    |> fetch_one()
  end

  @spec get_for_subject_by_logical_name(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) :: {:ok, Artifact.t()} | {:error, :not_found}
  def get_for_subject_by_logical_name(user_id, project_id, subject_type, subject_id, logical_name)
      when is_user_project_scope(user_id, project_id) and is_binary(subject_type) and
             is_binary(subject_id) and is_binary(logical_name) do
    user_id
    |> subject_artifacts_query(project_id, subject_type, subject_id)
    |> where([_artifact, link], link.logical_name == ^logical_name)
    |> select_link_fields()
    |> fetch_one()
  end

  defp select_link_fields(query) do
    select_merge(query, [_artifact, link], %{
      logical_name: link.logical_name,
      metadata: link.metadata
    })
  end

  defp subject_artifacts_query(user_id, project_id, subject_type, subject_id) do
    user_id
    |> scoped_links(project_id)
    |> where([_, link], link.subject_type == ^subject_type and link.subject_id == ^subject_id)
  end

  defp scoped_links(user_id, project_id) do
    Artifact
    |> join(:inner, [artifact], link in ArtifactLink, on: link.artifact_id == artifact.id)
    |> where_in_scope(user_id, project_id)
    |> where([_, link], link.user_id == ^user_id and link.project_id == ^project_id)
  end

  defp where_in_scope(query, user_id, project_id) do
    where(
      query,
      [artifact],
      artifact.user_id == ^user_id and artifact.project_id == ^project_id
    )
  end

  defp artifact_in_scope_query(user_id, artifact_id) do
    where(Artifact, [artifact], artifact.id == ^artifact_id and artifact.user_id == ^user_id)
  end

  defp fetch_one(query) do
    case Repo.one(query) do
      nil -> {:error, :not_found}
      artifact -> {:ok, artifact}
    end
  end

  defp apply_artifact_order(query) do
    order_by(query, [artifact], desc: artifact.inserted_at, desc: artifact.id)
  end

  defp project_exists?(user_id, project_id) do
    Project
    |> where([project], project.id == ^project_id and project.user_id == ^user_id)
    |> Repo.exists?()
  end
end
