defmodule Sacrum.HumanInputFixtures do
  @moduledoc "Workflow fixtures and assertions for human_input gate integration tests."

  import Ecto.Query
  import ExUnit.Assertions
  import Sacrum.OrchestratorFixtures

  alias Sacrum.{Accounts, Repo}
  alias Sacrum.Repo.Schemas.{StepExecution, TaskRun}

  @review_schema %{
    "type" => "object",
    "properties" => %{
      "decision" => %{"type" => "string", "enum" => ["revise", "done"]},
      "notes" => %{"type" => "string"}
    },
    "required" => ["decision", "notes"]
  }

  def setup_human_input_workflow(opts) do
    next_final? = Keyword.get(opts, :next_final?, false)
    next_prompt = Keyword.get(opts, :next_prompt, "After human input")
    human_config = Keyword.get(opts, :human_config, %{})

    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    human_step =
      create_step(user, workflow, %{
        name: "human_input",
        step_order: 1,
        step_type: "human_input",
        config: human_config
      })

    next_step =
      if next_final? do
        create_step(user, workflow, %{
          name: "after_human_input",
          step_order: 2,
          step_type: "finish"
        })
      else
        create_step(user, workflow, %{
          name: "after_human_input",
          step_order: 2,
          config: %{"prompt" => next_prompt}
        })
      end

    create_transition(user, human_step, next_step)
    {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: human_step.id})

    task = create_workspace_task(user, project)
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)

    %{
      user: user,
      project: project,
      workflow: workflow,
      human_step: human_step,
      next_step: next_step,
      task: task
    }
  end

  def setup_human_input_review_loop do
    user = create_user()
    project = create_project(user)
    workflow = create_workflow(user, project)

    human_step =
      create_step(user, workflow, %{
        name: "review",
        step_order: 1,
        step_type: "human_input",
        config: %{
          "question" => "Visit {{ execution.step_visit_count }}: {{ execution.handoff.notes }}",
          "artifact" => "resolution",
          "output_schema" => @review_schema
        }
      })

    finish_step =
      create_step(user, workflow, %{name: "done", step_order: 3, step_type: "finish"})

    route_step =
      create_step(user, workflow, %{
        name: "triage",
        step_order: 2,
        step_type: "route",
        config: %{
          "route_config" => %{
            "version" => 1,
            "match_policy" => "exactly_one",
            "rules" => [
              %{
                "id" => "revise",
                "when" => %{
                  "ref" => "previous_output.decision",
                  "op" => "eq",
                  "value" => "revise"
                },
                "transition" => %{"type" => "intra_workflow", "step_id" => human_step.id},
                "handoff" => %{"notes" => "{{ previous_output.notes }}"}
              }
            ],
            "default" => %{
              "transition" => %{"type" => "intra_workflow", "step_id" => finish_step.id}
            }
          }
        }
      })

    create_transition(user, human_step, route_step)
    create_transition(user, route_step, human_step)
    create_transition(user, route_step, finish_step)
    {:ok, _} = Accounts.Workflows.update(workflow, %{initial_step_id: human_step.id})

    task = create_workspace_task(user, project)
    {:ok, task} = Sacrum.Repo.TaskWorkflows.assign_workflow(task, workflow)

    %{user: user, task: task, human_step: human_step}
  end

  def park_at_gate(%{user: user, task: task}) do
    pid = start_orchestrator(task, user)
    await_exit(pid)
    [waiting_execution] = executions_for_task(task.id)
    waiting_execution
  end

  def attach_artifact(user, project, subject_type, subject_id, logical_name, body) do
    Accounts.Artifacts.create_and_link(
      user.id,
      project.id,
      %{filename: "#{logical_name}.json", body: body},
      %{subject_type: subject_type, subject_id: subject_id, logical_name: logical_name}
    )
  end

  def assert_still_waiting(task, waiting_execution) do
    reloaded_execution = Repo.get!(StepExecution, waiting_execution.id)
    assert reloaded_execution.status == "waiting"
    assert reloaded_execution.output == nil

    task_run = Repo.one!(from(run in TaskRun, where: run.task_id == ^task.id))
    assert task_run.status == :waiting
    assert task_run.latest_step_execution_id == waiting_execution.id
  end
end
