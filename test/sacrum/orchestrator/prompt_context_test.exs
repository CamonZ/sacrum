defmodule Sacrum.Orchestrator.PromptContextTest do
  use Sacrum.DataCase, async: true

  import Sacrum.OrchestratorFixtures,
    only: [create_user: 0, create_project: 1, create_task: 3, linear_workflow_fixture: 3]

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.{PromptContext, PromptRenderer}
  alias Sacrum.Repo

  setup do
    user = create_user()
    project = create_project(user)
    {workflow, [step]} = linear_workflow_fixture(user, project, [%{}])
    task = create_task(user, project, workflow)
    %{user: user, project: project, task: task, workflow: workflow, step: step}
  end

  describe "build_context/3" do
    test "combines task, execution, and workflow contexts", %{
      workflow: workflow,
      step: step,
      task: task
    } do
      step_with_workflow = Repo.preload(step, :workflow)
      task_with_workflow = Repo.preload(task, :workflow)

      execution_data = %{
        previous: %{output: "some output"},
        run_count: 2,
        completed_count: 1,
        failed_count: 1
      }

      context =
        PromptContext.build_context(task_with_workflow, execution_data, step_with_workflow)

      assert is_map(context)
      assert Map.has_key?(context, "task")
      assert Map.has_key?(context, "execution")
      assert Map.has_key?(context, "workflow")
      assert context["artifacts"] == %{"project" => %{}, "task" => %{}}

      assert context["task"]["id"] == to_string(task.id)
      assert context["task"]["title"] == task.title
      assert context["execution"]["run_count"] == 2
      assert context["workflow"]["name"] == workflow.name
    end

    test "build_context/4 adds a scoped identity-only TaskRun namespace", %{
      user: user,
      project: project,
      task: task
    } do
      {:ok, task_run} = Accounts.TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})

      {:ok, %{artifact: artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "task-run-result.json", body: "private task-run body"},
          %{subject_type: "task_run", subject_id: task_run.id, logical_name: "result"}
        )

      context = PromptContext.build_context(task, %{}, nil, task_run)

      assert context["artifacts"]["task_run"] == %{"result" => %{"id" => artifact.id}}
      refute inspect(context) =~ "private task-run body"

      {:ok, other_task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Other Task"})
      {:ok, other_run} = Accounts.TaskRuns.insert(user.id, project.id, other_task.id)

      assert PromptContext.build_context(task, %{}, nil, other_run)["artifacts"]["task_run"] ==
               %{}
    end

    test "handles nil workflow_step gracefully", %{task: task} do
      execution_data = %{
        inputs: %{review: %{"required" => true}},
        history: [
          %{
            step_name: "review",
            status: "completed",
            output: "raw",
            typed_output: %{"score" => 9}
          },
          %{step_name: "ignored", status: "failed", output: "no"}
        ]
      }

      context = PromptContext.build_context(task, execution_data, nil)

      assert context["task"]["id"] == to_string(task.id)
      assert context["workflow"] == %{}
      assert context["inputs"] == %{"review" => %{"required" => true}}
      assert context["steps"] == %{"review" => %{"output" => %{"score" => 9}}}
    end
  end

  describe "build_artifacts_context/1" do
    test "maps task logical names to identity-only values with bracket-compatible keys", %{
      user: user,
      project: project,
      task: task
    } do
      {:ok, %{artifact: result}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "result.json", body: "private result body"},
          %{subject_type: "task", subject_id: task.id, logical_name: "result"}
        )

      {:ok, %{artifact: hyphenated}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "build-output.json", body: "private build body"},
          %{subject_type: "task", subject_id: task.id, logical_name: "build-output"}
        )

      context = PromptContext.build_artifacts_context(task)

      assert context == %{
               "result" => %{"id" => result.id},
               "build-output" => %{"id" => hyphenated.id}
             }

      refute inspect(context) =~ "private result body"
      refute inspect(context) =~ "private build body"

      assert {:ok, rendered} =
               PromptRenderer.render(
                 ~s|result={{ artifacts["task"]["result"].id }} build={{ artifacts["task"]["build-output"].id }}|,
                 %{"artifacts" => %{"task" => context}}
               )

      assert rendered == "result=#{result.id} build=#{hyphenated.id}"
    end

    test "returns an empty task namespace when no named artifacts are attached", %{task: task} do
      assert PromptContext.build_artifacts_context(task) == %{}

      assert {:ok, rendered} =
               PromptRenderer.render(
                 ~s|missing={{ artifacts["task"]["missing"].id }}|,
                 %{"artifacts" => %{"task" => %{}}}
               )

      assert rendered == "missing="
    end

    test "does not expose artifacts attached to another task", %{
      user: user,
      project: project,
      workflow: workflow,
      task: task
    } do
      other_task = create_task(user, project, workflow)

      {:ok, %{artifact: _unrelated}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "unrelated.txt", body: "unrelated body"},
          %{subject_type: "task", subject_id: other_task.id, logical_name: "result"}
        )

      context = PromptContext.build_artifacts_context(task)

      assert context == %{}
      refute Map.has_key?(context, "result")
    end

    test "resolves project and task artifacts in explicit namespaces", %{
      user: user,
      project: project,
      task: task
    } do
      {:ok, %{artifact: project_result}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "project-result.json", body: "private project body"},
          %{subject_type: "project", subject_id: project.id, logical_name: "result"}
        )

      {:ok, %{artifact: task_result}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "task-result.json", body: "private task body"},
          %{subject_type: "task", subject_id: task.id, logical_name: "result"}
        )

      context = PromptContext.build_context(task, %{}, nil)

      assert context["artifacts"] == %{
               "project" => %{"result" => %{"id" => project_result.id}},
               "task" => %{"result" => %{"id" => task_result.id}}
             }

      refute inspect(context["artifacts"]) =~ "private project body"
      refute inspect(context["artifacts"]) =~ "private task body"

      assert {:ok, rendered} =
               PromptRenderer.render(
                 ~s|project={{ artifacts["project"]["result"].id }} task={{ artifacts["task"]["result"].id }}|,
                 context
               )

      assert rendered == "project=#{project_result.id} task=#{task_result.id}"
    end

    test "requires an explicit subject for the reusable resolver", %{
      user: user,
      project: project,
      task: task
    } do
      {:ok, %{artifact: artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "result.json", body: "private result body"},
          %{subject_type: "task", subject_id: task.id, logical_name: "result"}
        )

      assert PromptContext.build_artifacts_context(
               user.id,
               project.id,
               "task",
               task.id
             ) == %{"result" => %{"id" => artifact.id}}
    end

    test "does not resolve project or task artifacts from another project or user", %{
      user: user,
      task: task
    } do
      other_project = create_project(user)
      {other_workflow, _} = linear_workflow_fixture(user, other_project, [%{}])
      other_task = create_task(user, other_project, other_workflow)
      other_user = create_user()
      other_user_project = create_project(other_user)

      {:ok, _} =
        Accounts.Artifacts.create_and_link(
          user.id,
          other_project.id,
          %{filename: "other-project.json", body: "other project body"},
          %{subject_type: "project", subject_id: other_project.id, logical_name: "result"}
        )

      {:ok, _} =
        Accounts.Artifacts.create_and_link(
          user.id,
          other_project.id,
          %{filename: "other-task.json", body: "other task body"},
          %{subject_type: "task", subject_id: other_task.id, logical_name: "result"}
        )

      {:ok, _} =
        Accounts.Artifacts.create_and_link(
          other_user.id,
          other_user_project.id,
          %{filename: "other-user.json", body: "other user body"},
          %{subject_type: "project", subject_id: other_user_project.id, logical_name: "result"}
        )

      context = PromptContext.build_context(task, %{}, nil)

      assert context["artifacts"] == %{"project" => %{}, "task" => %{}}

      assert {:ok, rendered} =
               PromptRenderer.render(
                 ~s|project={{ artifacts["project"]["result"].id }} task={{ artifacts["task"]["result"].id }}|,
                 context
               )

      assert rendered == "project= task="
      refute inspect(context) =~ "other project body"
      refute inspect(context) =~ "other task body"
      refute inspect(context) =~ "other user body"
    end

    test "keeps hyphenated logical names isolated within each namespace", %{
      user: user,
      project: project,
      task: task
    } do
      {:ok, %{artifact: project_artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "project-build.json", body: "project build body"},
          %{
            subject_type: "project",
            subject_id: project.id,
            logical_name: "build-output"
          }
        )

      {:ok, %{artifact: task_artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "task-build.json", body: "task build body"},
          %{subject_type: "task", subject_id: task.id, logical_name: "build-output"}
        )

      context = PromptContext.build_context(task, %{}, nil)

      assert {:ok, rendered} =
               PromptRenderer.render(
                 ~s|project={{ artifacts["project"]["build-output"].id }} task={{ artifacts["task"]["build-output"].id }}|,
                 context
               )

      assert rendered == "project=#{project_artifact.id} task=#{task_artifact.id}"
    end
  end

  describe "historical StepExecution artifact context" do
    test "aligns identity-only artifacts to nearest-first history indexes", %{
      user: user,
      project: project,
      workflow: workflow,
      task: task
    } do
      {:ok, task_run} = Accounts.TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})

      {:ok, older_execution} =
        Accounts.StepExecutions.insert(user.id, %{
          task_id: task.id,
          project_id: project.id,
          task_run_id: task_run.id,
          workflow_id: workflow.id,
          step_name: "older",
          status: "completed"
        })

      {:ok, newer_execution} =
        Accounts.StepExecutions.insert(user.id, %{
          task_id: task.id,
          project_id: project.id,
          task_run_id: task_run.id,
          workflow_id: workflow.id,
          step_name: "newer",
          status: "completed"
        })

      {:ok, %{artifact: older_artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "older.json", body: "private older body"},
          %{
            subject_type: "step_execution",
            subject_id: older_execution.id,
            logical_name: "result"
          }
        )

      {:ok, %{artifact: newer_artifact}} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "newer.json", body: "private newer body"},
          %{
            subject_type: "step_execution",
            subject_id: newer_execution.id,
            logical_name: "result"
          }
        )

      {:ok, other_task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Other Task"})
      {:ok, other_run} = Accounts.TaskRuns.insert(user.id, project.id, other_task.id)

      {:ok, other_execution} =
        Accounts.StepExecutions.insert(user.id, %{
          task_id: other_task.id,
          project_id: project.id,
          task_run_id: other_run.id,
          workflow_id: workflow.id,
          step_name: "other",
          status: "completed"
        })

      {:ok, _} =
        Accounts.Artifacts.create_and_link(
          user.id,
          project.id,
          %{filename: "other.json", body: "private other body"},
          %{
            subject_type: "step_execution",
            subject_id: other_execution.id,
            logical_name: "result"
          }
        )

      execution_data = %{
        history: [
          %{id: newer_execution.id},
          %{id: older_execution.id},
          %{id: Ecto.UUID.generate()}
        ]
      }

      context = PromptContext.build_context(task, execution_data, nil, task_run)

      assert context["artifacts"]["step_execution"]["history"] == [
               %{"result" => %{"id" => newer_artifact.id}},
               %{"result" => %{"id" => older_artifact.id}},
               %{}
             ]

      refute inspect(context) =~ "private older body"
      refute inspect(context) =~ "private newer body"
      refute inspect(context) =~ "private other body"

      assert {:ok, rendered} =
               PromptRenderer.render(
                 ~s|newer={{ artifacts["step_execution"]["history"][0]["result"].id }} older={{ artifacts["step_execution"]["history"][1]["result"].id }} missing={{ artifacts["step_execution"]["history"][2]["result"].id }}|,
                 context
               )

      assert rendered ==
               "newer=#{newer_artifact.id} older=#{older_artifact.id} missing="
    end
  end
end
