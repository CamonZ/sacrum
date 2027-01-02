defmodule Sacrum.Repo.ExecutionPaths do
  @moduledoc """
  Loads the workflow graph a task can still walk on its machine, from the
  current definitions. Every query is scoped to the task's user and project.
  """
  import Ecto.Query

  alias Sacrum.Orchestrator.Routing.InterWorkflow
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{StepExecution, StepTransition, Task, TaskRun, Workflow}
  alias Sacrum.Repo.Schemas.{WorkflowStep, WorkflowTransition}
  alias Sacrum.Repo.TaskHierarchy
  alias Sacrum.Routing.RouteMode
  alias Sacrum.TaskRuns.Status
  alias Sacrum.Tasks.ExecutionPath

  @doc """
  The path of a task from its current step.

  `launching` is what is about to be sent. A step replaces the stored definition
  at the start of the path, because a run keeps the graph it loaded. An execution
  is the whole path, because its config is already committed.
  """
  @spec load(Task.t(), WorkflowStep.t() | StepExecution.t() | nil) :: ExecutionPath.t()
  def load(task, launching \\ nil)

  def load(task, %StepExecution{} = execution) do
    step = node_step(execution, execution.step_id, execution.step_name, nil)
    %ExecutionPath{task_id: task.id, start: step.id, steps: %{step.id => step}}
  end

  def load(task, %WorkflowStep{} = step) do
    {distributed?, _execution} = current_run(task)

    path = walkable(task, step.id, distributed?)
    stored = Map.get(path.steps, step.id, %{workflow_name: nil})
    launching = node_step(step, step.id, step.name, nil)

    # The run can still dispatch a step that has been deleted since it loaded.
    %{
      path
      | steps: Map.put(path.steps, step.id, %{launching | workflow_name: stored.workflow_name})
    }
  end

  def load(task, nil) do
    {distributed?, execution} = current_run(task)
    path = walkable(task, task.current_step_id, distributed?)

    case execution do
      # Not acknowledged yet, so it can still be sent and must match.
      %{status: "started"} ->
        update_start(path, &committed(&1, execution))

      # Accepted work continues. Later steps are checked before their dispatch.
      %{status: status, advanced_at: nil}
      when status in ["queued", "in_progress", "cancelling", "completed"] ->
        path |> update_start(&%{&1 | launched?: true}) |> ExecutionPath.only_start()

      _ ->
        path
    end
  end

  # Delivery takes the harness from the step and the rest from the execution.
  defp committed(%{profile: nil} = step, _execution), do: step

  defp committed(%{profile: %{harness: harness}} = step, execution),
    do: %{step | profile: WorkflowStep.execution_profile(%{execution | harness: harness})}

  defp update_start(%{steps: steps, start: start} = path, fun) when is_map_key(steps, start),
    do: %{path | steps: Map.update!(steps, start, fun)}

  defp update_start(path, _fun), do: path

  defp walkable(task, start, distributed?) do
    workflows = load_workflows(%{}, [task.workflow_id], task)
    waits? = Enum.any?(steps(workflows), &(&1.step_type == :wait_children))
    children = if waits?, do: local_children(task, distributed?), else: []
    workflows = load_workflows(workflows, Enum.map(children, & &1.workflow_id), task)

    %ExecutionPath{
      task_id: task.id,
      start: start,
      steps: Map.new(steps(workflows), &{&1.id, node_step(&1, &1.id, &1.name, workflows)}),
      next: next_steps(workflows),
      children: Enum.group_by(children, & &1.parent_id, &%{id: &1.id, start: &1.current_step_id})
    }
  end

  defp node_step(source, id, name, workflows) do
    workflow = workflows && workflows[source.workflow_id]

    %{
      id: id,
      name: name,
      type: source.step_type,
      workflow_id: source.workflow_id,
      workflow_name: workflow && workflow.name,
      profile: WorkflowStep.execution_profile(source),
      launched?: false
    }
  end

  defp steps(workflows),
    do: for({_, %{workflow_steps: steps}} <- workflows, step <- steps, do: step)

  # Visited IDs stay in the map, so workflows that lead back to each other load once.
  defp load_workflows(loaded, ids, task) do
    case ids |> Enum.uniq() |> Enum.reject(&(is_nil(&1) or is_map_key(loaded, &1))) do
      [] ->
        loaded

      ids ->
        found =
          Repo.all(
            from w in Workflow,
              where:
                w.id in ^ids and w.user_id == ^task.user_id and w.project_id == ^task.project_id,
              preload: [:workflow_steps, :transitions]
          )

        loaded = Map.merge(loaded, Map.from_keys(ids, nil))
        loaded = Map.merge(loaded, Map.new(found, &{&1.id, &1}))
        targets = for w <- found, %WorkflowTransition{} = t <- w.transitions, do: t.to_workflow_id

        load_workflows(loaded, targets, task)
    end
  end

  defp next_steps(workflows) do
    steps = steps(workflows)
    ids = Enum.map(steps, & &1.id)

    query =
      from t in StepTransition,
        where: t.from_step_id in ^ids,
        order_by: [t.from_step_id, t.to_step_id],
        select: {t.from_step_id, t.to_step_id}

    edges = query |> Repo.all() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Map.new(steps, fn
      %{step_type: :route} = step -> {step.id, route_targets(step, workflows)}
      step -> {step.id, Map.get(edges, step.id, [])}
    end)
  end

  defp route_targets(step, workflows) do
    case RouteMode.routing_mode(step) do
      {:ok, {:deterministic, program}} ->
        (program.rules ++ List.wrap(program.default))
        |> Enum.map(&route_target(&1.transition, workflows[step.workflow_id], workflows))
        |> Enum.uniq()

      {:error, _} ->
        [nil]
    end
  end

  defp route_target(%{type: :intra_workflow, step_id: id}, _source, _workflows), do: id

  defp route_target(%{type: :inter_workflow, workflow_id: id}, source, workflows) do
    with %{} = edge <- Enum.find(source.transitions, &(&1.to_workflow_id == id)),
         %Workflow{} = workflow <- workflows[id],
         {:ok, step} <- InterWorkflow.resolve_target_step(workflow, edge.target_step_id) do
      step.id
    else
      _ -> nil
    end
  end

  defp local_children(task, distributed?) do
    children = from t in Task, where: t.parent_id == ^task.id

    open =
      children
      |> TaskHierarchy.descendants_query()
      |> where([t], is_nil(t.completed_at))
      |> where([t], t.user_id == ^task.user_id and t.project_id == ^task.project_id)
      |> Repo.all()

    levels = Map.new([task | open], &{&1.id, &1.level})

    Enum.reject(
      open,
      &(distributed? and Task.independent_ticket?(levels[&1.parent_id], &1.level))
    )
  end

  # A task without a run gets the policy its next run would be created with.
  defp current_run(task) do
    active = Status.active_statuses()

    query =
      from r in TaskRun,
        join: root in TaskRun,
        on: root.id == coalesce(r.root_task_run_id, r.id),
        left_join: e in StepExecution,
        on:
          e.id == r.latest_step_execution_id and
            e.step_id == type(^task.current_step_id, :binary_id),
        where: r.task_id == ^task.id and r.user_id == ^task.user_id and r.status in ^active,
        select: {root.distributed_tickets, e}

    Repo.one(query) || {Application.get_env(:sacrum, :distributed_tickets, false), nil}
  end
end
