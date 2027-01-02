defmodule Sacrum.Tasks.ExecutionPath do
  @moduledoc """
  The steps a task can still reach on its current machine.

  A machine fits when it can run at least one path to the end of the run. The
  branch a route will take is unknown, so a branch that a machine cannot run
  does not exclude it, unless every path depends on such a step. Steps behind an
  unresolvable target are unknown and are checked when they are reached.

  Child tasks that share the workspace count as part of the `wait_children`
  step that runs them. A later run after a stop step is checked on its own.
  """
  alias Sacrum.Repo.Schemas.{BlockingStep, WorkflowStep}

  @enforce_keys [:task_id, :start]
  defstruct [:task_id, :start, steps: %{}, next: %{}, children: %{}]

  @type node_step :: %{
          id: binary(),
          name: String.t() | nil,
          type: atom(),
          workflow_id: binary() | nil,
          workflow_name: String.t() | nil,
          profile: WorkflowStep.execution_profile() | nil,
          launched?: boolean()
        }

  @type child :: %{id: binary(), start: binary() | nil}

  @typedoc "`next` holds nil for a target that cannot be resolved."
  @type t :: %__MODULE__{
          task_id: binary(),
          start: binary() | nil,
          steps: %{binary() => node_step()},
          next: %{binary() => [binary() | nil]},
          children: %{binary() => [child()]}
        }

  @typedoc "Whether all, some or none of the paths can run."
  @type coverage :: :all | :some | :none
  @type check :: (node_step() -> String.t() | nil)

  @doc "Limits the path to its first step."
  @spec only_start(t()) :: t()
  def only_start(path), do: %{path | next: %{}, children: %{}}

  @doc "Whether any step launches inference."
  @spec inference?(t()) :: boolean()
  def inference?(path), do: Enum.any?(path.steps, fn {_, step} -> step.profile != nil end)

  @doc "Finds how much of the path runs and which steps `check` stops it at."
  @spec assess(t(), check()) :: {coverage(), [BlockingStep.t()]}
  def assess(path, check) do
    {coverage, blocking} = assess_task(path, %{id: path.task_id, start: path.start}, check)
    {coverage, Enum.uniq_by(blocking, & &1.step_id)}
  end

  defp assess_task(path, task, check) do
    # A run that starts on a stop step continues past it.
    first =
      case path.steps[task.start] do
        %{type: :stop} -> Map.get(path.next, task.start, [])
        _ -> [task.start]
      end

    state = %{seen: MapSet.new(), ends?: false, partial?: false, blocking: []}
    state = visit(first, path, task, check, state)

    # A loop without an exit never ends, so all of it has to run.
    coverage =
      cond do
        state.blocking == [] and not state.partial? -> :all
        state.ends? or state.blocking == [] -> :some
        true -> :none
      end

    {coverage, state.blocking}
  end

  defp visit([], _path, _task, _check, state), do: state

  defp visit([id | rest], path, task, check, state) do
    step = path.steps[id]

    cond do
      is_nil(step) or step.type in [:finish, :stop] ->
        visit(rest, path, task, check, %{state | ends?: true})

      id in state.seen ->
        visit(rest, path, task, check, state)

      true ->
        state = %{state | seen: MapSet.put(state.seen, id)}

        case assess_step(path, task, step, check) do
          {:none, blocking} ->
            visit(rest, path, task, check, %{state | blocking: state.blocking ++ blocking})

          {coverage, _} ->
            state = %{state | partial?: state.partial? or coverage == :some}
            continue(Map.get(path.next, id, []), rest, path, task, check, state)
        end
    end
  end

  defp continue([], rest, path, task, check, state),
    do: visit(rest, path, task, check, %{state | ends?: true})

  defp continue(next, rest, path, task, check, state),
    do: visit(rest ++ next, path, task, check, state)

  defp assess_step(path, task, %{type: :wait_children}, check) do
    results =
      for child <- Map.get(path.children, task.id, []), do: assess_task(path, child, check)

    case for {:none, blocking} <- results, step <- blocking, do: step do
      [] -> {if(Enum.any?(results, &match?({:some, _}, &1)), do: :some, else: :all), []}
      blocking -> {:none, blocking}
    end
  end

  defp assess_step(_path, _task, %{profile: nil}, _check), do: {:all, []}

  defp assess_step(_path, task, step, check) do
    case check.(step) do
      nil -> {:all, []}
      problem -> {:none, [blocking_step(task, step, problem)]}
    end
  end

  defp blocking_step(task, step, problem) do
    %BlockingStep{
      task_id: task.id,
      workflow_id: step.workflow_id,
      workflow_name: step.workflow_name,
      step_id: step.id,
      step_name: step.name,
      operation: step.profile.operation,
      harness: step.profile.harness,
      provider: step.profile.provider,
      model: step.profile.model,
      problem: problem
    }
  end
end
