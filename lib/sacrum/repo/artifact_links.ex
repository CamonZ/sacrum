defmodule Sacrum.Repo.ArtifactLinks do
  @moduledoc """
  Database operations for artifact links.
  """

  use Sacrum.GenericRepo, schema: Sacrum.Repo.Schemas.ArtifactLink

  import Ecto.Query

  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Artifact
  alias Sacrum.Repo.Schemas.ArtifactLink
  alias Sacrum.Repo.Schemas.ArtifactLinkMetadata
  alias Sacrum.Repo.Schemas.Project
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.Repo.Schemas.TaskSection
  alias Sacrum.Repo.Schemas.Workflow

  defguardp is_user_project_scope(user_id, project_id)
            when is_binary(user_id) and is_binary(project_id)

  defguardp is_attrs(attrs) when is_map(attrs)

  @spec insert(String.t(), String.t(), String.t(), map()) ::
          {:ok, ArtifactLink.t()}
          | {:error, Ecto.Changeset.t()}
          | {:error, :artifact_scope_mismatch}
          | {:error, :subject_scope_mismatch}
  def insert(user_id, project_id, artifact_id, attrs)
      when is_user_project_scope(user_id, project_id) and is_binary(artifact_id) and
             is_attrs(attrs) do
    with :ok <- artifact_in_scope?(user_id, project_id, artifact_id),
         :ok <- subject_in_scope?(user_id, project_id, attrs) do
      %ArtifactLink{user_id: user_id, project_id: project_id, artifact_id: artifact_id}
      |> ArtifactLink.create_changeset(attrs)
      |> Repo.insert()
    end
  end

  @spec update(ArtifactLink.t(), map()) :: {:ok, ArtifactLink.t()} | {:error, Ecto.Changeset.t()}
  def update(%ArtifactLink{} = artifact_link, attrs) when is_attrs(attrs) do
    changeset = ArtifactLink.update_changeset(artifact_link, attrs)

    if unchanged_link?(artifact_link, changeset) do
      {:ok, artifact_link}
    else
      Repo.update(changeset)
    end
  end

  @doc """
  Links attached to each run or to any of its executions, newest first, by run ID.

  Runs without links, and runs of other accounts, have no entry.
  """
  @spec run_links(binary(), [binary()]) :: %{binary() => [map()]}
  def run_links(user_id, run_ids) when is_binary(user_id) and is_list(run_ids) do
    ArtifactLink
    |> join(:inner, [l], a in Artifact,
      on: a.id == l.artifact_id and a.user_id == l.user_id and a.project_id == l.project_id
    )
    |> join(:inner, [l], s in subquery(run_subjects(user_id, run_ids)),
      on:
        s.project_id == l.project_id and s.subject_type == l.subject_type and
          s.subject_id == l.subject_id
    )
    |> where([l], l.user_id == ^user_id)
    |> order_by([l], desc: l.inserted_at, desc: l.id)
    |> select(
      [l, _a, s],
      {s.run_id, map(l, [:id, :artifact_id, :subject_id, :subject_type, :logical_name])}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp run_subjects(user_id, run_ids) do
    runs = from r in TaskRun, where: r.user_id == ^user_id and r.id in ^run_ids

    executions =
      from r in runs,
        join: e in StepExecution,
        on: e.task_run_id == r.id and e.user_id == r.user_id and e.project_id == r.project_id,
        select: %{
          run_id: r.id,
          project_id: r.project_id,
          subject_type: "step_execution",
          subject_id: e.id
        }

    from r in runs,
      select: %{
        run_id: r.id,
        project_id: r.project_id,
        subject_type: "task_run",
        subject_id: r.id
      },
      union_all: ^executions
  end

  @spec list_by_subject(String.t(), String.t(), String.t(), String.t()) :: [ArtifactLink.t()]
  def list_by_subject(user_id, project_id, subject_type, subject_id)
      when is_user_project_scope(user_id, project_id) and is_binary(subject_type) and
             is_binary(subject_id) do
    ArtifactLink
    |> where(
      [link],
      link.user_id == ^user_id and link.project_id == ^project_id and
        link.subject_type == ^subject_type and link.subject_id == ^subject_id
    )
    |> order_by([link], desc: link.inserted_at, desc: link.id)
    |> Repo.all()
  end

  @spec list_by_artifact(String.t(), String.t(), String.t()) :: [ArtifactLink.t()]
  def list_by_artifact(user_id, project_id, artifact_id)
      when is_user_project_scope(user_id, project_id) and is_binary(artifact_id) do
    ArtifactLink
    |> where(
      [link],
      link.user_id == ^user_id and link.project_id == ^project_id and
        link.artifact_id == ^artifact_id
    )
    |> order_by([link], desc: link.inserted_at, desc: link.id)
    |> Repo.all()
  end

  @spec list_step_execution_identities(String.t(), String.t(), String.t(), String.t(), [
          String.t()
        ]) :: [
          map()
        ]
  def list_step_execution_identities(
        user_id,
        project_id,
        task_id,
        task_run_id,
        step_execution_ids
      )
      when is_user_project_scope(user_id, project_id) and is_binary(task_id) and
             is_binary(task_run_id) and is_list(step_execution_ids) do
    ArtifactLink
    |> join(:inner, [link], artifact in Artifact, on: artifact.id == link.artifact_id)
    |> join(:inner, [link, _artifact], execution in StepExecution,
      on: link.subject_type == "step_execution" and link.subject_id == execution.id
    )
    |> where([link, artifact, execution], link.user_id == ^user_id)
    |> where([link, artifact, execution], link.project_id == ^project_id)
    |> where([link, artifact, execution], artifact.user_id == ^user_id)
    |> where([link, artifact, execution], artifact.project_id == ^project_id)
    |> where([link, artifact, execution], execution.user_id == ^user_id)
    |> where([link, artifact, execution], execution.project_id == ^project_id)
    |> where([link, artifact, execution], execution.task_id == ^task_id)
    |> where([link, artifact, execution], execution.task_run_id == ^task_run_id)
    |> where([link, artifact, execution], execution.id in ^step_execution_ids)
    |> where([link, artifact, execution], not is_nil(link.logical_name))
    |> order_by([link, artifact, execution],
      asc: execution.inserted_at,
      asc: execution.id,
      asc: link.inserted_at,
      asc: link.id
    )
    |> select([link, artifact, execution], %{
      step_execution_id: execution.id,
      artifact_id: artifact.id,
      logical_name: link.logical_name
    })
    |> Repo.all()
  end

  defp unchanged_link?(%ArtifactLink{} = artifact_link, %Ecto.Changeset{valid?: true} = changeset) do
    updated = Ecto.Changeset.apply_changes(changeset)

    updated.logical_name == artifact_link.logical_name and
      ArtifactLinkMetadata.normalize(updated.metadata) ==
        ArtifactLinkMetadata.normalize(artifact_link.metadata)
  end

  defp unchanged_link?(_artifact_link, _changeset), do: false

  defp artifact_in_scope?(user_id, project_id, artifact_id) do
    exists? =
      Artifact
      |> where(
        [artifact],
        artifact.id == ^artifact_id and artifact.user_id == ^user_id and
          artifact.project_id == ^project_id
      )
      |> Repo.exists?()

    if exists?, do: :ok, else: {:error, :artifact_scope_mismatch}
  end

  defp subject_in_scope?(user_id, project_id, %{
         subject_type: subject_type,
         subject_id: subject_id
       }) do
    do_subject_in_scope?(user_id, project_id, subject_type, subject_id)
  end

  defp subject_in_scope?(user_id, project_id, %{
         "subject_type" => subject_type,
         "subject_id" => subject_id
       }) do
    do_subject_in_scope?(user_id, project_id, subject_type, subject_id)
  end

  defp subject_in_scope?(_user_id, _project_id, _attrs), do: :ok

  defp do_subject_in_scope?(user_id, project_id, subject_type, subject_id)
       when is_binary(subject_type) and is_binary(subject_id) do
    if subject_exists?(user_id, project_id, subject_type, subject_id) do
      :ok
    else
      {:error, :subject_scope_mismatch}
    end
  end

  defp do_subject_in_scope?(_user_id, _project_id, _subject_type, _subject_id), do: :ok

  defp subject_exists?(user_id, project_id, "task", subject_id) do
    Task
    |> where(
      [task],
      task.id == ^subject_id and task.user_id == ^user_id and task.project_id == ^project_id
    )
    |> Repo.exists?()
  end

  defp subject_exists?(user_id, project_id, "project", subject_id) do
    Project
    |> where(
      [project],
      project.id == ^subject_id and project.id == ^project_id and project.user_id == ^user_id
    )
    |> Repo.exists?()
  end

  defp subject_exists?(user_id, project_id, "task_section", subject_id) do
    TaskSection
    |> where(
      [section],
      section.id == ^subject_id and section.user_id == ^user_id and
        section.project_id == ^project_id
    )
    |> Repo.exists?()
  end

  defp subject_exists?(user_id, project_id, "workflow", subject_id) do
    Workflow
    |> where(
      [workflow],
      workflow.id == ^subject_id and workflow.user_id == ^user_id and
        workflow.project_id == ^project_id
    )
    |> Repo.exists?()
  end

  defp subject_exists?(user_id, project_id, "task_run", subject_id) do
    TaskRun
    |> where(
      [task_run],
      task_run.id == ^subject_id and task_run.user_id == ^user_id and
        task_run.project_id == ^project_id
    )
    |> Repo.exists?()
  end

  defp subject_exists?(user_id, project_id, "step_execution", subject_id) do
    StepExecution
    |> where(
      [execution],
      execution.id == ^subject_id and execution.user_id == ^user_id and
        execution.project_id == ^project_id
    )
    |> Repo.exists?()
  end

  defp subject_exists?(_user_id, _project_id, _subject_type, _subject_id), do: true
end
