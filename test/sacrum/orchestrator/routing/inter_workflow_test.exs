defmodule Sacrum.Orchestrator.Routing.InterWorkflowTest do
  use Sacrum.DataCase, async: true

  import Sacrum.OrchestratorFixtures,
    only: [
      create_user: 0,
      create_project: 1,
      create_workflow: 2,
      create_step: 3,
      create_workflow: 3
    ]

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.Routing.InterWorkflow
  alias Sacrum.Repo

  # ===== Setup helpers =====

  defp create_workflow_transition(user, from_workflow, to_workflow, attrs \\ %{}) do
    default_attrs = %{
      "from_workflow_id" => from_workflow.id,
      "to_workflow_id" => to_workflow.id,
      "project_id" => from_workflow.project_id,
      "label" => "transition"
    }

    {:ok, transition} =
      Accounts.WorkflowTransitions.insert(user.id, Map.merge(default_attrs, attrs))

    transition
  end

  # ===== Tests =====

  describe "validate_destination_workflow/2" do
    test "returns ok with workflow when destination is valid and in same project/user" do
      user = create_user()
      project = create_project(user)
      dest_workflow = create_workflow(user, project)

      data = %{project_id: project.id, user_id: user.id}

      result = InterWorkflow.validate_destination_workflow(data, dest_workflow.id)

      assert {:ok, workflow} = result
      assert workflow.id == dest_workflow.id
    end

    test "returns error when destination workflow not found" do
      user = create_user()
      project = create_project(user)

      data = %{project_id: project.id, user_id: user.id}

      # Use a valid UUID that doesn't exist
      fake_id = Ecto.UUID.generate()

      result = InterWorkflow.validate_destination_workflow(data, fake_id)

      assert result == {:error, :destination_workflow_not_found}
    end

    test "returns error when destination workflow belongs to different project" do
      user = create_user()
      project1 = create_project(user)
      project2 = create_project(user)
      workflow_in_project2 = create_workflow(user, project2)

      data = %{project_id: project1.id, user_id: user.id}

      result = InterWorkflow.validate_destination_workflow(data, workflow_in_project2.id)

      assert result == {:error, :destination_workflow_cross_project_or_user}
    end

    test "returns error when destination workflow belongs to different user" do
      user1 = create_user()
      user2 = create_user()
      project1 = create_project(user1)
      project2 = create_project(user2)
      workflow_in_user2 = create_workflow(user2, project2)

      data = %{project_id: project1.id, user_id: user1.id}

      result = InterWorkflow.validate_destination_workflow(data, workflow_in_user2.id)

      assert result == {:error, :destination_workflow_cross_project_or_user}
    end
  end

  describe "fetch_workflow_transition/2" do
    test "returns ok when transition exists" do
      user = create_user()
      project = create_project(user)
      from_workflow = create_workflow(user, project, %{"name" => "From Workflow"})
      to_workflow = create_workflow(user, project, %{"name" => "To Workflow"})
      create_workflow_transition(user, from_workflow, to_workflow)

      result = InterWorkflow.fetch_workflow_transition(from_workflow.id, to_workflow.id)

      assert {:ok, %{target_step_id: nil}} = result
    end

    test "returns error when transition does not exist" do
      user = create_user()
      project = create_project(user)
      from_workflow = create_workflow(user, project, %{"name" => "From Workflow"})
      to_workflow = create_workflow(user, project, %{"name" => "To Workflow"})

      result = InterWorkflow.fetch_workflow_transition(from_workflow.id, to_workflow.id)

      assert result == {:error, :no_workflow_transition}
    end
  end

  describe "workflow transition targets" do
    test "returns target_step_id when transition has explicit target" do
      user = create_user()
      project = create_project(user)
      from_workflow = create_workflow(user, project, %{"name" => "From"})
      to_workflow = create_workflow(user, project, %{"name" => "To"})
      target_step = create_step(user, to_workflow, %{"name" => "target_step"})

      _transition =
        create_workflow_transition(user, from_workflow, to_workflow, %{
          "target_step_id" => target_step.id
        })

      result = InterWorkflow.fetch_workflow_transition(from_workflow.id, to_workflow.id)

      assert {:ok, transition} = result
      assert transition.target_step_id == target_step.id
    end

    test "returns nil when transition has no explicit target" do
      user = create_user()
      project = create_project(user)
      from_workflow = create_workflow(user, project, %{"name" => "From"})
      to_workflow = create_workflow(user, project, %{"name" => "To"})

      create_workflow_transition(user, from_workflow, to_workflow)

      result = InterWorkflow.fetch_workflow_transition(from_workflow.id, to_workflow.id)

      assert {:ok, %{target_step_id: nil}} = result
    end
  end

  describe "resolve_target_step/2" do
    test "returns ok with explicit target step when target_step_id is provided" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      target_step = create_step(user, workflow, %{"name" => "target"})

      result =
        InterWorkflow.resolve_target_step(Repo.preload(workflow, :workflow_steps), target_step.id)

      assert {:ok, step} = result
      assert step.id == target_step.id
    end

    test "returns error when explicit target_step_id is not found" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      # Use a valid UUID that doesn't exist
      fake_id = Ecto.UUID.generate()

      result = InterWorkflow.resolve_target_step(Repo.preload(workflow, :workflow_steps), fake_id)

      assert result == {:error, :target_step_not_found}
    end

    test "returns initial step when target_step_id is nil and initial_step_id is set" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      initial_step = create_step(user, workflow, %{"name" => "initial", "step_order" => 1})

      {:ok, workflow_updated} =
        Accounts.Workflows.update(workflow, %{initial_step_id: initial_step.id})

      workflow_with_steps = Repo.preload(workflow_updated, :workflow_steps)

      result = InterWorkflow.resolve_target_step(workflow_with_steps, nil)

      assert {:ok, step} = result
      assert step.id == initial_step.id
    end

    test "returns first step by step_order when target_step_id is nil and no initial_step_id" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)
      step1 = create_step(user, workflow, %{"name" => "step1", "step_order" => 1})
      _step2 = create_step(user, workflow, %{"name" => "step2", "step_order" => 2})

      workflow_with_steps = Repo.preload(workflow, :workflow_steps)

      result = InterWorkflow.resolve_target_step(workflow_with_steps, nil)

      assert {:ok, step} = result
      assert step.id == step1.id
    end

    test "returns error when workflow has no steps" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      workflow_with_steps = Repo.preload(workflow, :workflow_steps)

      result = InterWorkflow.resolve_target_step(workflow_with_steps, nil)

      assert result == {:error, :destination_workflow_has_no_steps}
    end

    test "returns error when initial_step_id is not found" do
      user = create_user()
      project = create_project(user)
      workflow = create_workflow(user, project)

      # Set initial_step_id to a non-existent step (use a valid UUID format)
      fake_id = "00000000-0000-0000-0000-000000000000"

      {:ok, workflow_with_initial} =
        Repo.update(Ecto.Changeset.change(workflow, %{initial_step_id: fake_id}))

      workflow_with_steps = Repo.preload(workflow_with_initial, :workflow_steps)

      result = InterWorkflow.resolve_target_step(workflow_with_steps, nil)

      assert result == {:error, :initial_step_not_found}
    end
  end
end
