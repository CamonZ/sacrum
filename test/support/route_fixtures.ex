defmodule Sacrum.RouteFixtures do
  @moduledoc "Persisted deterministic route scenarios shared by routing tests."

  import Ecto.Query

  import Sacrum.OrchestratorFixtures,
    only: [
      create_transition: 4,
      create_workflow: 3,
      create_user: 0,
      create_project: 1,
      create_task_run: 2
    ]

  import Sacrum.TestWorkspace, only: [assign_workspace: 2]

  alias Sacrum.{Accounts, Repo}
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}
  alias Sacrum.Routing.RouteConfig

  def configured_intra_fixture(handoff_template \\ route_handoff_template(), session \\ nil) do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project, %{name: "Intra route workflow"})

    source =
      create_step(user, workflow, %{
        "name" => "source",
        "step_order" => 1,
        "config" => %{"output_schema" => predecessor_schema(["review"])}
      })

    destination = create_step(user, workflow, %{"name" => "review", "step_order" => 3})

    route =
      create_step(user, workflow, %{
        "name" => "route",
        "step_order" => 2,
        "step_type" => "route",
        "config" => %{
          "route_config" =>
            route_config(
              %{"type" => "intra_workflow", "step_id" => destination.id},
              handoff_template,
              session && session.(source)
            )
        }
      })

    create_transition(user, route, destination, nil)
    create_transition(user, source, route, nil)

    {:ok, _workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: source.id})
    task = create_task(user, project, workflow)
    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: route.id))
    task_run = create_task_run(user, task)
    source_handoff = %{"review" => "needed"}
    handoff = rendered_handoff(source_handoff)

    source_execution =
      create_source_execution(user, task, workflow, source, task_run, source_handoff)

    task_run = update_cursor(task_run, source_execution.id)

    {:ok, program} = RouteConfig.decode(route.config.route_config)

    %{
      data: fsm_data(user, project, task, task_run, workflow, source, route, destination),
      destination: destination,
      handoff: handoff,
      program: program,
      route: route,
      source_execution: source_execution,
      source_handoff: source_handoff,
      task: task,
      task_run: task_run,
      workflow: workflow
    }
  end

  def deterministic_audit(task_id, route_step_id) do
    Repo.one!(
      from(e in StepExecution,
        where: e.task_id == ^task_id and e.step_id == ^route_step_id and e.status == "completed"
      )
    )
  end

  def fsm_data(user, project, task, task_run, workflow, source, route, destination \\ nil) do
    steps =
      [source, route, destination]
      |> Enum.reject(&is_nil/1)
      |> Map.new(&{&1.id, &1})

    transitions =
      case destination do
        nil -> %{source.id => [route.id], route.id => []}
        destination -> %{source.id => [route.id], route.id => [destination.id]}
      end

    %{
      user_id: user.id,
      project_id: project.id,
      task: task,
      task_run_id: task_run.id,
      task_run: task_run,
      workflow: workflow,
      steps: steps,
      transitions: transitions,
      transition_sessions: %{},
      slot_id: nil,
      pending_handoff: nil,
      pending_session: nil
    }
  end

  def create_source_execution(user, task, workflow, source, task_run, handoff) do
    {:ok, execution} =
      Accounts.StepExecutions.insert(user.id, %{
        task_id: task.id,
        project_id: task.project_id,
        workflow_id: workflow.id,
        task_run_id: task_run.id,
        step_id: source.id,
        step_name: source.name,
        step_type: :llm_inference,
        status: "completed",
        output: Jason.encode!(%{"route" => %{"result" => "approved", "handoff" => handoff}})
      })

    execution
  end

  def update_cursor(task_run, execution_id) do
    {:ok, task_run} =
      task_run
      |> TaskRun.update_changeset(%{latest_step_execution_id: execution_id})
      |> Repo.update()

    task_run
  end

  def route_config(transition, handoff_template, session \\ nil) do
    rule =
      maybe_put_session(
        maybe_put_handoff(
          %{
            "id" => "approved",
            "when" => %{
              "ref" => "previous_output.route.result",
              "op" => "eq",
              "value" => "approved"
            },
            "transition" => transition
          },
          handoff_template
        ),
        session
      )

    %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [rule],
      "default" => %{"transition" => transition}
    }
  end

  def route_handoff_template do
    %{
      "review" => "{{ previous_output.route.handoff.review }}",
      "result" => "{{ previous_output.route.result }}",
      "visit" => "{{ execution.step_visit_count }}"
    }
  end

  def rendered_handoff(source_handoff) do
    %{
      "review" => source_handoff["review"],
      "result" => "approved",
      "visit" => 1
    }
  end

  def predecessor_schema(handoff_keys) do
    handoff_properties = Map.new(handoff_keys, &{&1, %{"type" => "string"}})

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
              "required" => handoff_keys,
              "properties" => handoff_properties
            }
          }
        }
      },
      "required" => ["route"],
      "additionalProperties" => false
    }
  end

  def create_task(user, project, workflow) do
    {:ok, task} = Accounts.Tasks.insert(user.id, project.id, %{title: "Deterministic route task"})
    task = assign_workspace(task, user.id)
    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end

  def create_step(user, workflow, attrs) do
    user |> Sacrum.OrchestratorFixtures.create_step(workflow, attrs) |> Repo.preload(:workflow)
  end

  defp maybe_put_session(decision, nil), do: decision
  defp maybe_put_session(decision, session), do: Map.put(decision, "session", session)

  defp maybe_put_handoff(decision, nil), do: decision
  defp maybe_put_handoff(decision, handoff), do: Map.put(decision, "handoff", handoff)
end
