defmodule Sacrum.Orchestrator.TaskCompletionTest do
  use Sacrum.DataCase, async: true

  import Sacrum.OrchestratorFixtures,
    only: [
      create_workflow: 2,
      create_user: 0,
      create_project: 1,
      create_step: 3,
      create_task: 3
    ]

  alias Sacrum.Orchestrator.{FSMData, TaskCompletion}
  alias Sacrum.Repo

  describe "handle_completion/1" do
    test "sets completed_at and returns updated task in data" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      _step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)

      assert task.completed_at == nil

      data = %FSMData{user_id: user.id, project_id: project.id, task: task}

      {:ok, :completed, new_data} = TaskCompletion.handle_completion(data)

      assert new_data.task.completed_at != nil
      assert new_data.task.id == task.id
    end

    test "does not complete task when task run completion cannot be prepared" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      _step = create_step(user, workflow, %{})
      task = create_task(user, project, workflow)

      data = %FSMData{
        user_id: user.id,
        project_id: project.id,
        task: task,
        task_run_id: Ecto.UUID.generate()
      }

      assert {:error, :task_run_not_found} = TaskCompletion.handle_completion(data)
      assert Repo.get!(Sacrum.Repo.Schemas.Task, task.id).completed_at == nil
    end
  end
end
