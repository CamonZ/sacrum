defmodule Sacrum.Accounts.Artifacts do
  @moduledoc """
  User-scoped artifact operations.

  Artifacts are project-scoped files that can be attached to supported subjects
  without depending on API resolver modules.
  """

  alias Ecto.Multi

  alias Sacrum.Orchestrator.Routing.HumanInput
  alias Sacrum.Repo
  alias Sacrum.Repo.ArtifactLinks
  alias Sacrum.Repo.Artifacts, as: ArtifactsRepo
  alias Sacrum.Repo.Schemas.{Artifact, ArtifactLink, ArtifactLinkMetadata, ArtifactRevision}

  defdelegate run_links(user_id, project_id, run_id), to: ArtifactLinks

  @dialyzer {:no_opaque, create_and_link: 4, append_artifact_completion: 5}

  @doc """
  Retrieve an artifact in the caller's ownership scope.
  """
  @spec get(String.t(), String.t()) :: {:ok, Artifact.t()} | {:error, :not_found}
  def get(user_id, artifact_id) when is_binary(user_id) and is_binary(artifact_id) do
    ArtifactsRepo.get_in_scope(user_id, artifact_id)
  end

  @doc """
  Retrieve an artifact in the caller's project scope with its deterministic
  attachment logical name and metadata.
  """
  @spec get_presentation(String.t(), String.t(), String.t()) ::
          {:ok, Artifact.t()} | {:error, :not_found}
  def get_presentation(user_id, project_id, artifact_id)
      when is_binary(user_id) and is_binary(project_id) and is_binary(artifact_id) do
    ArtifactsRepo.get_presentation(user_id, project_id, artifact_id)
  end

  @doc """
  List every version of an artifact in the caller's ownership scope, newest first.

  The first entry is the current version. `producing_execution_id` is nil when
  no execution is known to have produced a version.
  """
  @spec list_revisions(String.t(), String.t()) ::
          {:ok, [ArtifactRevision.t()]} | {:error, :not_found}
  def list_revisions(user_id, artifact_id) when is_binary(user_id) and is_binary(artifact_id) do
    case ArtifactsRepo.list_revisions(user_id, artifact_id) do
      [] -> {:error, :not_found}
      revisions -> {:ok, revisions}
    end
  end

  @doc "Retrieve one version of an artifact in the caller's ownership scope."
  @spec get_revision(String.t(), String.t(), integer()) ::
          {:ok, ArtifactRevision.t()} | {:error, :not_found}
  defdelegate get_revision(user_id, artifact_id, revision), to: ArtifactsRepo, as: :fetch_revision

  @doc """
  Create an artifact and attach it to a supported subject.

  Attaching a waiting human_input StepExecution's configured `artifact`
  resolves that gate in the same transaction: the body must be JSON that
  satisfies the gate's `output_schema`, otherwise nothing is stored. The
  resumed TaskRun is scheduled after commit.
  """
  @spec create_and_link(String.t(), String.t(), map(), map()) ::
          {:ok, %{artifact: Artifact.t(), link: ArtifactLink.t()}}
          | {:error, Ecto.Changeset.t()}
          | {:error,
             :not_found
             | :artifact_scope_mismatch
             | :subject_scope_mismatch
             | :human_input_execution_not_waiting}
          | {:error, {:invalid_human_input_json | :invalid_human_input, term()}}
  def create_and_link(user_id, project_id, artifact_attrs, link_attrs)
      when is_binary(user_id) and is_binary(project_id) and is_map(artifact_attrs) and
             is_map(link_attrs) do
    Multi.new()
    |> append_artifact_completion(user_id, project_id, artifact_attrs, link_attrs)
    |> append_create_and_link_multi(user_id, fn _ -> {project_id, artifact_attrs} end, fn _ ->
      link_attrs
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{artifact: artifact, link: link} = changes} ->
        if completion = changes[:completion], do: HumanInput.schedule_resumed_run(completion)
        {:ok, %{artifact: artifact_with_link(artifact, link), link: link}}

      {:error, _, reason, _} ->
        {:error, reason}
    end
  end

  @doc """
  Appends a scoped artifact insert and its attachment. Builders derive the
  project and attributes from earlier operations in the same transaction. When
  the artifact completes a human_input execution, it records that execution as
  its producer.
  """
  @spec append_create_and_link_multi(
          Multi.t(),
          binary(),
          (map() -> {binary(), map()}),
          (map() -> map())
        ) :: Multi.t()
  def append_create_and_link_multi(multi, user_id, artifact_params, link_attrs) do
    multi
    |> Multi.run(:artifact, fn _, changes ->
      {project_id, attrs} = artifact_params.(changes)
      ArtifactsRepo.insert(user_id, project_id, attrs, completed_execution_id(changes))
    end)
    |> Multi.run(:link, fn _, %{artifact: artifact} = changes ->
      ArtifactLinks.insert(user_id, artifact.project_id, artifact.id, link_attrs.(changes))
    end)
  end

  defp completed_execution_id(%{completion: %{execution: execution}}), do: execution.id
  defp completed_execution_id(_changes), do: nil

  # Acquire gate locks before inserting the unique attachment, as draft submission does.
  defp append_artifact_completion(multi, user_id, project_id, artifact, link) do
    with "step_execution" <- attr(link, :subject_type),
         {:ok, id} <- Ecto.UUID.cast(attr(link, :subject_id)),
         name when is_binary(name) <- attr(link, :logical_name),
         body when is_binary(body) <- attr(artifact, :body),
         false <- String.trim_leading(body) == "" do
      HumanInput.append_completion_multi(multi, user_id, id, {:artifact, project_id, name, body})
    else
      _ -> multi
    end
  end

  defp attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  @doc """
  Update an artifact and optionally replace its sole attachment.

  Changing file fields keeps the superseded version in the artifact's revisions.
  Attachment replacement preserves the existing metadata unless the caller
  supplies a replacement value.
  Artifacts with multiple links require callers to update file fields without
  changing attachments.
  """
  @spec update(String.t(), String.t(), map(), map() | nil) ::
          {:ok, Artifact.t()}
          | {:error,
             Ecto.Changeset.t()
             | :not_found
             | :artifact_scope_mismatch
             | :subject_scope_mismatch
             | :ambiguous_attachment}
  def update(user_id, artifact_id, artifact_attrs, attachment_attrs \\ nil)
      when is_binary(user_id) and is_binary(artifact_id) and is_map(artifact_attrs) and
             (is_map(attachment_attrs) or is_nil(attachment_attrs)) do
    Repo.transaction(fn ->
      with {:ok, artifact} <- ArtifactsRepo.get_in_scope_for_update(user_id, artifact_id),
           {:ok, updated_artifact} <- ArtifactsRepo.update(artifact, artifact_attrs),
           {:ok, link} <- maybe_update_attachment(updated_artifact, attachment_attrs) do
        artifact_with_optional_link(updated_artifact, link)
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Delete an artifact owned by the user. Its links and revisions are deleted by the
  database cascade.
  """
  @spec delete(String.t(), String.t()) ::
          {:ok, Artifact.t()} | {:error, Ecto.Changeset.t() | :not_found}
  def delete(user_id, artifact_id) when is_binary(user_id) and is_binary(artifact_id) do
    with {:ok, artifact} <- ArtifactsRepo.get_in_scope(user_id, artifact_id) do
      ArtifactsRepo.delete(artifact)
    end
  end

  @doc """
  List artifacts attached to a subject within the caller's user and project scope.
  """
  @spec list_for_subject(String.t(), String.t(), String.t(), String.t()) :: [
          Artifact.t()
        ]
  def list_for_subject(user_id, project_id, subject_type, subject_id)
      when is_binary(user_id) and is_binary(project_id) and is_binary(subject_type) and
             is_binary(subject_id) do
    ArtifactsRepo.list_for_subject(user_id, project_id, subject_type, subject_id)
  end

  @doc """
  List identity-only artifact attachments for a subject.

  The returned maps contain only the artifact UUID and logical name; the
  artifact body is never selected.
  """
  @spec list_identities_for_subject(String.t(), String.t(), String.t(), String.t()) :: [map()]
  def list_identities_for_subject(user_id, project_id, subject_type, subject_id)
      when is_binary(user_id) and is_binary(project_id) and is_binary(subject_type) and
             is_binary(subject_id) do
    ArtifactsRepo.list_identities_for_subject(user_id, project_id, subject_type, subject_id)
  end

  @spec list_prompt_identities(String.t(), String.t(), String.t(), String.t() | nil, [String.t()]) ::
          [map()]
  defdelegate list_prompt_identities(user_id, project_id, task_id, run_id, execution_ids),
    to: ArtifactsRepo

  @doc """
  List identity-only artifact attachments for StepExecutions in one TaskRun.

  The query is bulk and returns only StepExecution ids, artifact ids, and
  logical names. Artifact bodies are never selected.
  """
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
      when is_binary(user_id) and is_binary(project_id) and is_binary(task_id) and
             is_binary(task_run_id) and is_list(step_execution_ids) do
    ArtifactLinks.list_step_execution_identities(
      user_id,
      project_id,
      task_id,
      task_run_id,
      step_execution_ids
    )
  end

  @doc """
  Retrieve an artifact attached to a subject by its stable per-link logical name.
  """
  @spec get_for_subject_by_logical_name(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) ::
          {:ok, Artifact.t()} | {:error, :not_found}
  def get_for_subject_by_logical_name(user_id, project_id, subject_type, subject_id, logical_name)
      when is_binary(user_id) and is_binary(project_id) and is_binary(subject_type) and
             is_binary(subject_id) and is_binary(logical_name) do
    ArtifactsRepo.get_for_subject_by_logical_name(
      user_id,
      project_id,
      subject_type,
      subject_id,
      logical_name
    )
  end

  defp maybe_update_attachment(_artifact, nil), do: {:ok, nil}

  defp maybe_update_attachment(%Artifact{} = artifact, %{subject_type: _, subject_id: _} = attrs) do
    maybe_replace_attachment(artifact, attrs)
  end

  defp maybe_update_attachment(
         %Artifact{} = artifact,
         %{
           "subject_type" => _,
           "subject_id" => _
         } = attrs
       ) do
    maybe_replace_attachment(artifact, attrs)
  end

  defp maybe_update_attachment(%Artifact{} = artifact, attrs) do
    case ArtifactLinks.list_by_artifact(artifact.user_id, artifact.project_id, artifact.id) do
      [link] -> ArtifactLinks.update(link, attrs)
      [] -> {:error, :not_found}
      [_first, _second | _rest] -> {:error, :ambiguous_attachment}
    end
  end

  defp maybe_replace_attachment(%Artifact{} = artifact, attachment_attrs) do
    case ArtifactLinks.list_by_artifact(artifact.user_id, artifact.project_id, artifact.id) do
      [] -> insert_replacement_link(artifact, attachment_attrs, %{})
      [link] -> replace_link(artifact, link, attachment_attrs)
      [_first, _second | _rest] -> {:error, :ambiguous_attachment}
    end
  end

  defp replace_link(artifact, link, attachment_attrs) do
    with {:ok, replacement} <-
           insert_replacement_link(
             artifact,
             attachment_attrs,
             link.metadata,
             link.logical_name
           ),
         {:ok, _deleted_link} <- ArtifactLinks.delete(link) do
      {:ok, replacement}
    end
  end

  defp insert_replacement_link(
         artifact,
         attachment_attrs,
         metadata,
         logical_name \\ nil
       ) do
    logical_name = attachment_logical_name(attachment_attrs, logical_name)

    attrs =
      attachment_attrs
      |> Map.delete("logical_name")
      |> Map.put(:metadata, metadata_params(metadata))
      |> Map.put(:logical_name, logical_name)

    ArtifactLinks.insert(artifact.user_id, artifact.project_id, artifact.id, attrs)
  end

  defp attachment_logical_name(attrs, default) do
    cond do
      Map.has_key?(attrs, :logical_name) -> Map.fetch!(attrs, :logical_name)
      Map.has_key?(attrs, "logical_name") -> Map.fetch!(attrs, "logical_name")
      true -> default
    end
  end

  defp artifact_with_link(artifact, link) do
    %{
      artifact
      | logical_name: link.logical_name,
        metadata: metadata_params(link.metadata)
    }
  end

  defp artifact_with_optional_link(artifact, nil), do: artifact
  defp artifact_with_optional_link(artifact, link), do: artifact_with_link(artifact, link)

  defp metadata_params(%ArtifactLinkMetadata{} = metadata) do
    case ArtifactLinkMetadata.normalize(metadata) do
      nil ->
        nil

      %ArtifactLinkMetadata{} = normalized ->
        %{
          "version" => normalized.version,
          "content_kind" => normalized.content_kind,
          "format" => normalized.format,
          "origin" => normalized.origin,
          "presentation" => normalized.presentation,
          "extensions" => normalized.extensions
        }
    end
  end

  defp metadata_params(metadata), do: metadata
end
