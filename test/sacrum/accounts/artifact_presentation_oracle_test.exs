defmodule Sacrum.Accounts.ArtifactPresentationOracleTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts.{Artifacts, Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.ArtifactLinks
  alias Sacrum.Repo.Artifacts, as: ArtifactsRepo
  alias Sacrum.Repo.Schemas.{ArtifactLink, ArtifactLinkMetadata}
  alias Sacrum.Repo.TaskSections
  alias Sacrum.Repo.Users

  setup do
    user = create_user("presentation-oracle")
    other_user = create_user("presentation-other")
    other_project = create_project(user, "Unrelated Presentation Project")

    %{user: user, other_user: other_user, other_project: other_project}
  end

  property "get_presentation/3 matches the attachment precedence oracle across attachment topologies",
           %{user: user, other_user: other_user, other_project: other_project} do
    check all(
            project_link <- optional_link_attrs_gen(),
            task_specs <- list_of(task_spec_gen(), min_length: 0, max_length: 4),
            include_section_link? <- boolean(),
            max_runs: 40
          ) do
      project = create_project(user)

      {:ok, artifact} =
        ArtifactsRepo.insert(user.id, project.id, %{
          filename: "presentation.md",
          body: "# Presentation body"
        })

      created_project_link =
        case project_link do
          nil ->
            nil

          attrs ->
            link_artifact(user, project, artifact, "project", project.id, attrs)
        end

      created_task_links =
        for {archived?, deleted?, attach?, attrs} <- task_specs do
          {:ok, task} = Tasks.insert(user.id, project.id, %{title: "Task"})

          task =
            if archived? do
              {:ok, archived} = Tasks.update(task, %{archived: true})
              archived
            else
              task
            end

          link =
            if attach? do
              link_artifact(user, project, artifact, "task", task.id, attrs)
            end

          if deleted? do
            {:ok, _} = Tasks.delete(task)
          end

          %{task_id: task.id, deleted?: deleted?, link: link}
        end

      if include_section_link? do
        {:ok, section_task} = Tasks.insert(user.id, project.id, %{title: "Section host"})

        {:ok, section} =
          TaskSections.insert(section_task, %{
            section_type: "testing_criterion",
            content: "Non-presentation subject"
          })

        link_artifact(user, project, artifact, "task_section", section.id, %{
          logical_name: "section-only",
          metadata: metadata_map("raw")
        })
      end

      expected = oracle_presentation(created_project_link, created_task_links)
      actual = Artifacts.get_presentation(user.id, project.id, artifact.id)

      assert_presentation_matches(actual, expected, artifact)

      assert {:error, :not_found} =
               Artifacts.get_presentation(user.id, other_project.id, artifact.id)

      assert {:error, :not_found} =
               Artifacts.get_presentation(other_user.id, project.id, artifact.id)
    end
  end

  property "update/4 skips artifact_link UPDATE queries when logical_name and metadata are unchanged",
           %{user: user} do
    check all(
            initial_logical_name <- logical_name_gen(),
            initial_metadata <- optional_metadata_gen(),
            commands <- list_of(update_command_gen(), min_length: 1, max_length: 12),
            max_runs: 30
          ) do
      project = create_project(user)

      {:ok, %{artifact: artifact, link: initial_link}} =
        Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "model.md", body: "initial"},
          %{
            subject_type: "project",
            subject_id: project.id,
            logical_name: initial_logical_name,
            metadata: initial_metadata
          }
        )

      initial_link = Repo.get!(ArtifactLink, initial_link.id)

      initial_model = %{
        logical_name: initial_link.logical_name,
        metadata: initial_link.metadata,
        updated_at: initial_link.updated_at
      }

      Enum.reduce(commands, initial_model, fn command, model ->
        attrs = command_attrs(command, model)
        expected_outcome = predict_update(command, model)

        {result, link_update_count} =
          count_artifact_link_updates(fn ->
            Artifacts.update(user.id, artifact.id, %{}, attrs)
          end)

        persisted_link = Repo.get!(ArtifactLink, initial_link.id)

        case expected_outcome do
          :invalid ->
            assert {:error, %Ecto.Changeset{}} = result
            assert link_update_count == 0
            assert persisted_link.logical_name == model.logical_name
            assert persisted_link.metadata == model.metadata
            assert persisted_link.updated_at == model.updated_at
            model

          :noop ->
            assert {:ok, updated_artifact} = result
            assert link_update_count == 0
            assert updated_artifact.logical_name == model.logical_name
            assert updated_artifact.metadata == metadata_to_map(model.metadata)
            assert persisted_link.logical_name == model.logical_name
            assert persisted_link.metadata == model.metadata
            assert persisted_link.updated_at == model.updated_at
            model

          {:changed, next_logical_name, next_metadata} ->
            assert {:ok, updated_artifact} = result
            assert link_update_count == 1
            assert updated_artifact.logical_name == next_logical_name
            assert updated_artifact.metadata == next_metadata
            assert persisted_link.logical_name == next_logical_name
            assert metadata_to_map(persisted_link.metadata) == next_metadata

            %{
              logical_name: persisted_link.logical_name,
              metadata: persisted_link.metadata,
              updated_at: persisted_link.updated_at
            }
        end
      end)
    end
  end

  defp oracle_presentation(%ArtifactLink{} = project_link, _task_links), do: {:ok, project_link}

  defp oracle_presentation(nil, task_links) do
    task_links
    |> Enum.filter(fn %{deleted?: deleted?, link: link} -> not deleted? and not is_nil(link) end)
    |> Enum.min_by(& &1.task_id, fn -> nil end)
    |> case do
      nil -> :not_found
      %{link: link} -> {:ok, link}
    end
  end

  defp assert_presentation_matches(actual, :not_found, _artifact) do
    assert {:error, :not_found} = actual
  end

  defp assert_presentation_matches(actual, {:ok, expected_link}, artifact) do
    assert {:ok, resolved} = actual
    assert resolved.id == artifact.id
    assert resolved.filename == artifact.filename
    assert resolved.body == artifact.body
    assert resolved.logical_name == expected_link.logical_name

    assert ArtifactLinkMetadata.normalize(resolved.metadata) ==
             ArtifactLinkMetadata.normalize(expected_link.metadata)
  end

  defp optional_link_attrs_gen do
    one_of([
      constant(nil),
      link_attrs_gen()
    ])
  end

  defp task_spec_gen do
    tuple({boolean(), boolean(), boolean(), link_attrs_gen()})
  end

  defp link_attrs_gen do
    fixed_map(%{
      logical_name: logical_name_gen(),
      metadata: optional_metadata_gen()
    })
  end

  defp logical_name_gen do
    member_of([nil, "plan", "summary", "diagram"])
  end

  defp optional_metadata_gen do
    one_of([constant(nil), metadata_gen()])
  end

  defp metadata_gen do
    member_of([
      metadata_map("raw"),
      metadata_map("rendered"),
      metadata_map("transcript")
    ])
  end

  defp update_command_gen do
    one_of([
      constant(:noop_metadata),
      constant(:noop_logical_name),
      constant(:noop_both),
      tuple({constant(:set_logical_name), logical_name_gen()}),
      tuple({constant(:set_metadata), metadata_gen()}),
      tuple({constant(:set_both), logical_name_gen(), metadata_gen()}),
      constant(:invalid_logical_name),
      constant(:invalid_metadata)
    ])
  end

  defp command_attrs(:noop_metadata, model), do: %{metadata: metadata_to_map(model.metadata)}
  defp command_attrs(:noop_logical_name, model), do: %{logical_name: model.logical_name}

  defp command_attrs(:noop_both, model) do
    %{logical_name: model.logical_name, metadata: metadata_to_map(model.metadata)}
  end

  defp command_attrs({:set_logical_name, logical_name}, _model), do: %{logical_name: logical_name}
  defp command_attrs({:set_metadata, metadata}, _model), do: %{metadata: metadata}

  defp command_attrs({:set_both, logical_name, metadata}, _model) do
    %{logical_name: logical_name, metadata: metadata}
  end

  defp command_attrs(:invalid_logical_name, _model), do: %{logical_name: "   "}

  defp command_attrs(:invalid_metadata, _model) do
    %{metadata: Map.put(metadata_map("raw"), "version", 2)}
  end

  defp predict_update(:noop_metadata, _model), do: :noop
  defp predict_update(:noop_logical_name, _model), do: :noop
  defp predict_update(:noop_both, _model), do: :noop
  defp predict_update(:invalid_logical_name, _model), do: :invalid
  defp predict_update(:invalid_metadata, _model), do: :invalid

  defp predict_update({:set_logical_name, next_name}, model) do
    current_metadata = metadata_to_map(model.metadata)

    if next_name == model.logical_name do
      :noop
    else
      {:changed, next_name, current_metadata}
    end
  end

  defp predict_update({:set_metadata, next_metadata}, model) do
    current_metadata = metadata_to_map(model.metadata)

    if next_metadata == current_metadata do
      :noop
    else
      {:changed, model.logical_name, next_metadata}
    end
  end

  defp predict_update({:set_both, next_name, next_metadata}, model) do
    current_metadata = metadata_to_map(model.metadata)

    if next_name == model.logical_name and next_metadata == current_metadata do
      :noop
    else
      {:changed, next_name, next_metadata}
    end
  end

  defp count_artifact_link_updates(fun) do
    caller = self()
    handler_id = {:artifact_link_update_counter, make_ref()}

    :telemetry.attach(
      handler_id,
      [:sacrum, :repo, :query],
      fn _event, _measurements, metadata, target ->
        if self() == target and is_binary(metadata.query) and
             String.starts_with?(metadata.query, "UPDATE \"artifact_links\"") do
          send(target, {:artifact_link_update_query, handler_id})
        end
      end,
      caller
    )

    try do
      result = fun.()
      {result, drain_update_count(handler_id, 0)}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_update_count(handler_id, count) do
    receive do
      {:artifact_link_update_query, ^handler_id} -> drain_update_count(handler_id, count + 1)
    after
      0 -> count
    end
  end

  defp metadata_map(presentation) do
    %{
      "version" => 1,
      "content_kind" => "conversation",
      "format" => "jsonl",
      "origin" => "harness",
      "presentation" => presentation,
      "extensions" => %{"mode" => presentation}
    }
  end

  defp metadata_to_map(metadata) do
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

  defp link_artifact(user, project, artifact, subject_type, subject_id, attrs) do
    link_attrs =
      Map.merge(
        %{subject_type: subject_type, subject_id: subject_id},
        attrs
      )

    {:ok, link} = ArtifactLinks.insert(user.id, project.id, artifact.id, link_attrs)
    link
  end

  defp create_user(prefix) do
    suffix = System.unique_integer([:positive])
    username_prefix = String.replace(prefix, "-", "_")

    {:ok, user} =
      Users.insert(%{
        email: "#{prefix}-#{suffix}@example.com",
        username: "#{username_prefix}_#{suffix}",
        password: "password123"
      })

    user
  end

  defp create_project(user, name \\ nil) do
    suffix = System.unique_integer([:positive])
    {:ok, project} = Projects.insert(user.id, %{name: name || "Presentation Project #{suffix}"})
    project
  end
end
