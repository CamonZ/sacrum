defmodule Sacrum.Orchestrator.Routing.RouteRecoveryTest do
  use Sacrum.DataCase, async: true

  import Sacrum.OrchestratorFixtures,
    only: [
      create_step: 3,
      create_user: 0,
      create_project: 1,
      create_workflow: 2,
      create_task_run: 2,
      route_config_fixture: 1
    ]

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.Routing.RouteRecovery
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.TaskRun

  test "restores the persisted deterministic handoff without reevaluating the route" do
    %{user: user, project: project, task: task, route: route, destination: destination} =
      fixture()

    task_run = create_task_run(user, task)

    route_execution =
      create_route_execution(user, task, route, task_run, destination.id, %{
        "review" => "required"
      })

    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: destination.id))
    task_run = update_cursor(task_run, route_execution.id)

    assert {:ok, recovered} = RouteRecovery.restore(fsm_data(user, project, task, task_run))
    assert recovered.pending_handoff == %{"review" => "required"}
    assert recovered.pending_session == nil
  end

  test "restores the persisted session directive with the handoff" do
    %{user: user, project: project, task: task, route: route, destination: destination} =
      fixture()

    task_run = create_task_run(user, task)
    session = %{"mode" => "resume", "step_id" => destination.id}

    route_execution =
      create_route_execution(user, task, route, task_run, destination.id, nil, %{
        "session" => session
      })

    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: destination.id))
    task_run = update_cursor(task_run, route_execution.id)

    assert {:ok, recovered} = RouteRecovery.restore(fsm_data(user, project, task, task_run))
    assert {:ok, recovered.pending_session} == Sacrum.Routing.SessionDirective.parse(session)
    assert recovered.pending_handoff == nil
  end

  test "leaves ordinary TaskRun cursors unchanged" do
    %{user: user, project: project, task: task} = fixture()
    task_run = create_task_run(user, task)

    assert {:ok, recovered} = RouteRecovery.restore(fsm_data(user, project, task, task_run))
    assert recovered.pending_handoff == nil
  end

  test "restores a deterministic route without a handoff as no pending handoff" do
    %{user: user, project: project, task: task, route: route, destination: destination} =
      fixture()

    task_run = create_task_run(user, task)

    route_execution = create_route_execution(user, task, route, task_run, destination.id, nil)

    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: destination.id))
    task_run = update_cursor(task_run, route_execution.id)

    assert {:ok, recovered} = RouteRecovery.restore(fsm_data(user, project, task, task_run))
    assert recovered.pending_handoff == nil
  end

  test "returns the missing TaskRun error" do
    %{user: user, project: project, task: task} = fixture()
    data = fsm_data(user, project, task, %{id: Ecto.UUID.generate()})

    assert {:error, :task_run_not_found} = RouteRecovery.restore(data)
  end

  test "restores an inter-workflow audit after the task has left the source workflow" do
    %{user: user, project: project, task: task, route: route} = fixture()
    destination_workflow = create_workflow(user, project)

    destination =
      create_step(user, destination_workflow, %{
        name: "next",
        step_order: 1,
        step_type: :llm_inference
      })

    task_run = create_task_run(user, task)

    route_execution =
      create_route_execution(user, task, route, task_run, destination_workflow.id, %{}, %{
        "transition_type" => "inter_workflow"
      })

    {:ok, task} =
      Repo.update(
        Ecto.Changeset.change(task, %{
          current_step_id: destination.id,
          workflow_id: destination_workflow.id
        })
      )

    task_run = update_cursor(task_run, route_execution.id)

    assert {:ok, recovered} = RouteRecovery.restore(fsm_data(user, project, task, task_run))
    assert recovered.pending_handoff == %{}
  end

  describe "step transition session directives" do
    test "restores the directive of the edge from the cursor's step to the current step" do
      %{user: user, project: project, task: task, source: source, destination: destination} =
        fixture()

      task_run = create_task_run(user, task)
      execution = create_completed_execution(user, task, source, task_run)
      {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: destination.id))
      task_run = update_cursor(task_run, execution.id)

      sessions = %{
        {source.id, destination.id} => %Sacrum.Routing.SessionDirective{
          mode: :resume,
          step_id: destination.id
        },
        {source.id, Ecto.UUID.generate()} => %Sacrum.Routing.SessionDirective{mode: :new}
      }

      assert {:ok, recovered} =
               RouteRecovery.restore(fsm_data(user, project, task, task_run, sessions))

      assert recovered.pending_session == %Sacrum.Routing.SessionDirective{
               mode: :resume,
               step_id: destination.id
             }

      assert recovered.pending_handoff == nil
    end

    test "leaves no directive when the traversed edge carries none" do
      %{user: user, project: project, task: task, source: source, destination: destination} =
        fixture()

      task_run = create_task_run(user, task)
      execution = create_completed_execution(user, task, source, task_run)
      {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: destination.id))
      task_run = update_cursor(task_run, execution.id)

      assert {:ok, recovered} = RouteRecovery.restore(fsm_data(user, project, task, task_run))
      assert recovered.pending_session == nil
    end

    test "keeps a directive already pending in memory" do
      %{user: user, project: project, task: task, source: source, destination: destination} =
        fixture()

      task_run = create_task_run(user, task)
      execution = create_completed_execution(user, task, source, task_run)
      {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: destination.id))
      task_run = update_cursor(task_run, execution.id)
      pending = %Sacrum.Routing.SessionDirective{mode: :fork, step_id: source.id}

      data = %{
        fsm_data(user, project, task, task_run, %{
          {source.id, destination.id} => %Sacrum.Routing.SessionDirective{mode: :new}
        })
        | pending_session: pending
      }

      assert {:ok, %{pending_session: ^pending}} = RouteRecovery.restore(data)
    end
  end

  test "rejects a deterministic route record whose destination disagrees with the task" do
    %{user: user, project: project, task: task, route: route, destination: destination} =
      fixture()

    task_run = create_task_run(user, task)
    route_execution = create_route_execution(user, task, route, task_run, destination.id, %{})
    task_run = update_cursor(task_run, route_execution.id)

    assert {:error, :route_destination_mismatch} =
             RouteRecovery.restore(fsm_data(user, project, task, task_run))
  end

  defp fixture do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    source =
      create_step(user, workflow, %{
        name: "source",
        step_order: 1,
        step_type: :llm_inference,
        config: %{"output_schema" => predecessor_schema()}
      })

    destination =
      create_step(user, workflow, %{name: "destination", step_order: 3, step_type: :llm_inference})

    route =
      create_step(user, workflow, %{
        name: "route",
        step_order: 2,
        step_type: :route,
        config: %{"route_config" => route_config_fixture(destination.id)}
      })

    create_step_transition(user, source, route)
    create_step_transition(user, route, destination)
    {:ok, workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})
    task = create_task(user, project, workflow)

    %{
      user: user,
      project: project,
      task: task,
      route: route,
      source: source,
      destination: destination
    }
  end

  defp predecessor_schema do
    %{
      "type" => "object",
      "properties" => %{
        "route" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["result", "handoff"],
          "properties" => %{
            "result" => %{"type" => "string", "enum" => ["approved"]},
            "handoff" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => [],
              "properties" => %{}
            }
          }
        }
      },
      "required" => ["route"],
      "additionalProperties" => false
    }
  end

  defp create_step_transition(user, from_step, to_step) do
    {:ok, transition} =
      Accounts.StepTransitions.insert(user.id, %{
        from_step_id: from_step.id,
        to_step_id: to_step.id,
        project_id: from_step.project_id
      })

    transition
  end

  defp create_route_execution(user, task, route, task_run, destination_id, handoff, opts \\ %{}) do
    transition_type = Map.get(opts, "transition_type", "intra_workflow")

    {:ok, execution} =
      Accounts.StepExecutions.insert(user.id, %{
        task_id: task.id,
        task_run_id: task_run.id,
        project_id: task.project_id,
        workflow_id: task.workflow_id,
        step_id: route.id,
        step_name: route.name,
        step_type: :route,
        status: "completed",
        handoff: handoff,
        context: %{
          "route" =>
            Map.merge(
              %{"mode" => "deterministic", "source_execution_id" => Ecto.UUID.generate()},
              Map.take(opts, ["session"])
            )
        },
        transition_result:
          Jason.encode!(%{"dest_id" => destination_id, "transition_type" => transition_type})
      })

    execution
  end

  defp fsm_data(user, project, task, task_run, transition_sessions \\ %{}) do
    %{
      user_id: user.id,
      project_id: project.id,
      task: task,
      task_run_id: task_run.id,
      transition_sessions: transition_sessions,
      pending_handoff: nil,
      pending_session: nil
    }
  end

  defp create_completed_execution(user, task, step, task_run) do
    {:ok, execution} =
      Accounts.StepExecutions.insert(user.id, %{
        task_id: task.id,
        task_run_id: task_run.id,
        project_id: task.project_id,
        workflow_id: task.workflow_id,
        step_id: step.id,
        step_name: step.name,
        step_type: step.step_type,
        status: "completed"
      })

    execution
  end

  defp update_cursor(task_run, execution_id) do
    {:ok, task_run} =
      task_run
      |> TaskRun.update_changeset(%{latest_step_execution_id: execution_id})
      |> Repo.update()

    task_run
  end

  defp create_task(user, project, workflow) do
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Route recovery task"})
    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end
end
