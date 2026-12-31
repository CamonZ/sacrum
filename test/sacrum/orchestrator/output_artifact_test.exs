defmodule Sacrum.Orchestrator.OutputArtifactTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Ecto.Multi
  alias Sacrum.Accounts
  alias Sacrum.Accounts.Artifacts
  alias Sacrum.Orchestrator.{FSMData, OutputArtifact}
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{Artifact, WorkflowStep}

  @output_schema %{
    "type" => "object",
    "properties" => %{"result" => %{"type" => "string"}},
    "required" => ["result"],
    "additionalProperties" => false
  }

  defp create_scope do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Sacrum.Repo.Users.insert(%{
        email: "output-artifact-#{suffix}@example.com",
        username: "output_artifact_#{suffix}",
        password: "password123"
      })

    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Output Artifact Project"})
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Output Artifact Task"})

    %{user: user, project: project, task: task}
  end

  defp step do
    %WorkflowStep{
      config: %WorkflowStep.Config.LlmInference{output_schema: @output_schema},
      persistence_options: %{"artifact" => %{"logical_name" => "step_result"}}
    }
  end

  property "only committed writes change an artifact's body and the first write establishes its identity" do
    %{user: user, project: project} = create_scope()
    commands = tuple({member_of([:commit, :rollback]), string(:printable, max_length: 40)})

    check all(sequence <- list_of(commands, max_length: 8), max_runs: 15) do
      {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Artifact model"})
      data = %FSMData{user_id: user.id, project_id: project.id, task: task}

      prefix = [
        {:rollback, "absent"},
        {:commit, "ready"},
        {:rollback, "discard"},
        {:commit, "```json\n{}```"}
      ]

      Enum.reduce(prefix ++ sequence, nil, fn {action, value}, previous ->
        body = Jason.encode!(%{"result" => value})
        prepared = OutputArtifact.prepare(step(), "  " <> body)
        multi = OutputArtifact.append_upsert_multi(Multi.new(), data, prepared, :write)

        expected =
          case action do
            :commit ->
              assert {:ok, %{write: artifact}} = Repo.transaction(multi)
              {if(previous, do: elem(previous, 0), else: artifact.id), body}

            :rollback ->
              assert {:error, :later, :abort, %{write: rolled_back}} =
                       multi
                       |> Multi.run(:later, fn _, _ -> {:error, :abort} end)
                       |> Repo.transaction()

              if is_nil(previous), do: refute(Repo.get(Artifact, rolled_back.id))
              previous
          end

        stored = Artifacts.list_for_subject(user.id, project.id, "task", task.id)
        assert Enum.map(stored, &{&1.id, &1.body}) == List.wrap(expected)

        assert Enum.all?(
                 stored,
                 &(&1.filename == "step_result.json" and &1.logical_name == "step_result")
               )

        expected
      end)
    end
  end

  test "malformed output and schema violations fail preparation while unconfigured steps skip it" do
    assert {:error, :invalid_json} = OutputArtifact.prepare(step(), "not json")

    assert {:error, {:validation_failed, [_ | _]}} =
             OutputArtifact.prepare(step(), ~s({"result":123}))

    assert {:ok, :skip} = OutputArtifact.prepare(%WorkflowStep{}, "not json")
  end

  test "completed execution selection and artifact writes both enforce user and project scope" do
    %{user: user, project: project, task: task} = create_scope()
    workflow = Fixtures.create_workflow(user, project)
    source = Fixtures.create_step(user, workflow, %{})
    run = Fixtures.create_task_run(user, task)
    output = ~s({"result":"ready"})

    execution =
      Fixtures.create_step_execution(user, task, workflow, source, %{
        "task_run_id" => run.id,
        "output" => output
      })

    data = %FSMData{user_id: user.id, project_id: project.id, task: task, task_run_id: run.id}
    step = %{step() | id: source.id}
    prepared = OutputArtifact.prepare(step, output, execution.id)

    for cursor <- [nil, execution.id] do
      scoped = %{data | current_execution_id: cursor}
      assert OutputArtifact.prepare_completed(scoped, step) == prepared

      assert {:error, :completed_execution_not_found} =
               OutputArtifact.prepare_completed(%{scoped | task_run_id: nil}, step)

      for bad_scope <- [
            %{scoped | user_id: nil},
            %{scoped | project_id: nil},
            %{scoped | task: %{task | id: nil}},
            %{scoped | user_id: Ecto.UUID.generate()},
            %{scoped | project_id: Ecto.UUID.generate()}
          ] do
        assert {:error, :completed_execution_not_found} =
                 OutputArtifact.prepare_completed(bad_scope, step)

        assert {:error, :output_artifact, :subject_scope_mismatch, %{}} =
                 Multi.new()
                 |> OutputArtifact.append_upsert_multi(bad_scope, prepared)
                 |> Repo.transaction()
      end
    end

    assert [] == Artifacts.list_for_subject(user.id, project.id, "task", task.id)
  end
end
