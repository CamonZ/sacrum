defmodule Sacrum.OrchestratorFixtures do
  @moduledoc "Shared builders for persisted orchestrator scenarios."

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  import Ecto.Query

  alias Sacrum.Orchestrator.{TaskFSMSupervisor, TaskOrchestrator, TaskRegistry}
  alias Sacrum.Repo.Schemas.StepExecution
  alias Sacrum.Repo.Schemas.Task

  alias Sacrum.{Accounts, Repo}
  import Sacrum.DataCase, only: [workflow_step_attrs: 1]

  def create_user(attrs \\ %{}) do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Repo.Users.insert(
        Map.merge(
          %{
            email: "orchestrator#{suffix}@example.com",
            username: "orch#{suffix}",
            password: "password123"
          },
          attrs
        )
      )

    user
  end

  def create_project(user) do
    {:ok, project} =
      Accounts.Projects.insert(user.id, %{name: "Project #{System.unique_integer([:positive])}"})

    project
  end

  def create_workflow(user, project, attrs \\ %{}) do
    {:ok, workflow} =
      Accounts.Workflows.insert(
        user.id,
        project.id,
        Map.put_new(
          Map.new(attrs, fn {key, value} -> {to_string(key), value} end),
          "name",
          "Workflow #{System.unique_integer([:positive])}"
        )
      )

    workflow
  end

  def create_step(user, workflow, attrs) do
    default_attrs = %{
      "name" => "Step #{System.unique_integer([:positive])}",
      "step_order" => 1,
      "workflow_id" => workflow.id,
      "project_id" => workflow.project_id
    }

    attrs =
      Map.merge(default_attrs, Map.new(attrs, fn {key, value} -> {to_string(key), value} end))

    config = %{
      "agents" => ["test"],
      "skills" => ["test_skill"],
      "agent_config" => %{"model" => "test-model"},
      "prompt" => "default prompt"
    }

    attrs =
      if to_string(Map.get(attrs, "step_type", "llm_inference")) == "llm_inference",
        do: Map.update(attrs, "config", config, &Map.merge(config, &1)),
        else: attrs

    {:ok, step} = Accounts.WorkflowSteps.insert(user.id, workflow_step_attrs(attrs))
    step
  end

  def create_task(user, project, workflow) do
    {:ok, task} =
      Accounts.Tasks.insert(user.id, project.id, %{
        title: "Task #{System.unique_integer([:positive])}",
        description: "A test task description",
        level: "ticket",
        tags: ["test"]
      })

    {:ok, task} = Repo.TaskWorkflows.assign_workflow(task, workflow)
    task
  end

  def create_transition(user, from_step, to_step, label \\ "next") do
    {:ok, transition} =
      Accounts.StepTransitions.insert(user.id, %{
        "from_step_id" => from_step.id,
        "to_step_id" => to_step.id,
        "project_id" => from_step.project_id,
        "label" => label
      })

    transition
  end

  def create_task_run(user, task, attrs \\ %{}) do
    {:ok, task_run} =
      Accounts.TaskRuns.insert(
        user.id,
        task.project_id,
        task.id,
        Map.merge(%{status: :executing}, attrs)
      )

    task_run
  end

  def create_step_execution(user, task, workflow, step, attrs) do
    default_attrs = %{
      "task_id" => task.id,
      "project_id" => task.project_id,
      "workflow_id" => workflow.id,
      "step_name" => step.name,
      "step_id" => step.id,
      "status" => "completed"
    }

    {:ok, execution} =
      Accounts.StepExecutions.insert(user.id, Map.merge(default_attrs, attrs))

    execution
  end

  def route_config_fixture(target_id) do
    %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [
        %{
          "id" => "task-level",
          "when" => %{"ref" => "task.level", "op" => "eq", "value" => "task"},
          "transition" => %{"type" => "intra_workflow", "step_id" => target_id}
        }
      ],
      "default" => %{"transition" => %{"type" => "intra_workflow", "step_id" => target_id}}
    }
  end

  def linear_workflow_fixture(user, project, step_attrs) do
    workflow = create_workflow(user, project)

    steps =
      for {attrs, order} <- Enum.with_index(step_attrs, 1),
          do: create_step(user, workflow, Map.put_new(attrs, "step_order", order))

    [first | _] = steps

    Enum.each(Enum.zip(steps, tl(steps)), fn {source, destination} ->
      create_transition(user, source, destination)
    end)

    {:ok, workflow} = Accounts.Workflows.update(workflow, %{initial_step_id: first.id})
    {workflow, steps}
  end

  def subscribe_to_dispatch(task) do
    SacrumWeb.Endpoint.subscribe("daemon:#{Task.workspace_daemon(task)}")
  end

  def start_orchestrator!(task, user, opts \\ []) do
    start_supervised!({TaskOrchestrator, [task_id: task.id, user_id: user.id] ++ opts})
  end

  def await_dispatch(task, pid), do: await_dispatch_payload(task, pid).id

  def await_dispatch_payload(%{id: task_id}, pid) do
    assert_receive %Phoenix.Socket.Broadcast{
                     event: "run_step",
                     payload: %{task_id: ^task_id, id: execution_id} = payload
                   },
                   2000

    # Wait until the dispatch callback has installed the active execution in FSM state.
    assert {:executing, %{current_execution_id: ^execution_id}} = :sys.get_state(pid)
    payload
  end

  def await_exit(pid) do
    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}
                   when reason in [:normal, :shutdown, :noproc],
                   2000
  end

  def create_workspace_task(user, project) do
    {:ok, task} =
      Accounts.Tasks.insert(user.id, project.id, %{
        title: "Integration Task",
        description: "test",
        level: "task",
        priority: "medium",
        tags: ["test"]
      })

    Sacrum.TestWorkspace.assign_workspace(task, user.id)
  end

  # The public stop API terminates children of this application supervisor.
  def start_orchestrator(task, user, opts \\ []) do
    child_spec = {TaskOrchestrator, [task_id: task.id, user_id: user.id] ++ opts}
    {:ok, pid} = TaskFSMSupervisor.start_child(child_spec)
    ExUnit.Callbacks.on_exit(fn -> ensure_terminated(pid) end)
    pid
  end

  defp ensure_terminated(pid) do
    _ = TaskFSMSupervisor.terminate_child(pid)
    await_exit(pid)
  end

  def wait_for_registry_clear(task_id) do
    name = {:via, Registry, {TaskRegistry, task_id}}
    if pid = GenServer.whereis(name), do: await_exit(pid)
    assert GenServer.whereis(name) == nil
  end

  def executions_for_task(task_id) do
    Repo.all(
      from(e in StepExecution,
        where: e.task_id == ^task_id,
        order_by: [asc: e.inserted_at]
      )
    )
  end
end
