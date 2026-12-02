defmodule Sacrum.Orchestrator.PromptContext do
  @moduledoc """
  Builds the shared typed context from task, execution, and workflow data.
  Liquid templates consume it during rendering; execute steps snapshot all
  six namespaces unchanged for daemon-owned variable binding.

  All keys at every nesting level are strings — Solid requires it.
  """

  alias Sacrum.MapKeys
  alias Sacrum.Orchestrator.PromptContext.Loader
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Repo.Schemas.WorkflowStep

  @section_type_map %{
    "testing_criterion" => "testing_criteria",
    "constraint" => "constraints",
    "goal" => "goals",
    "anti_pattern" => "anti_patterns",
    "assumption" => "assumptions",
    "checklist_item" => "checklist_items",
    "context" => "context",
    "current_behavior" => "current_behavior",
    "desired_behavior" => "desired_behavior",
    "failure_test" => "failure_tests"
  }

  @doc """
  Builds the complete `task`, `execution`, `inputs`, `steps`, `workflow`, and
  `artifacts` context for rendering and execution snapshots.

  `task` should have associations preloaded (see `Sacrum.Repo.Tasks.preload_for_rendering/1`).
  `execution_data` is the map returned by `ExecutionHistory.build_execution_data/3`.
  `workflow_step` may be `nil` to omit the workflow section.
  """
  @spec build_context(
          Sacrum.Repo.Schemas.Task.t(),
          map(),
          Sacrum.Repo.Schemas.WorkflowStep.t() | nil
        ) :: map()
  def build_context(task, execution_data, workflow_step) do
    build(task, execution_data, workflow_step, Loader.load(task))
  end

  @spec build_context(
          Task.t(),
          map(),
          WorkflowStep.t() | nil,
          Sacrum.Repo.Schemas.TaskRun.t() | nil
        ) :: map()
  def build_context(task, execution_data, workflow_step, task_run) do
    identities = Loader.load(task, task_run, execution_data[:history] || [])
    build(task, execution_data, workflow_step, identities)
  end

  @doc "Builds a typed snapshot from preloaded task data and scoped artifact identities."
  @spec build(Task.t(), map(), WorkflowStep.t() | nil, Loader.identities()) :: map()
  def build(task, execution_data, workflow_step, identities) do
    MapKeys.stringify_keys(%{
      "task" => build_task_context(task),
      "execution" => build_execution_context(execution_data),
      "inputs" => string_keyed_map(execution_data[:inputs]),
      "steps" => build_named_step_outputs(execution_data[:history]),
      "workflow" => build_workflow_context(workflow_step, task),
      "artifacts" => artifact_namespaces(identities)
    })
  end

  defp artifact_namespaces(identities) do
    base = %{
      "project" => identities_to_context(Map.get(identities, :project, [])),
      "task" => identities_to_context(Map.get(identities, :task, []))
    }

    case identities do
      %{task_run: run, step_history: history} ->
        Map.merge(base, %{
          "task_run" => identities_to_context(run),
          "step_execution" => %{"history" => Enum.map(history, &identities_to_context/1)}
        })

      _ ->
        base
    end
  end

  defp identities_to_context(identities) do
    Map.new(identities, fn %{id: artifact_id, logical_name: logical_name} ->
      {logical_name, %{"id" => artifact_id}}
    end)
  end

  @doc """
  Builds the task context: id, title, description, level, tags, worktree, code_refs,
  plus one entry per section type (constraints, goals, etc.).
  """
  @spec build_task_context(Sacrum.Repo.Schemas.Task.t()) :: map()
  def build_task_context(task) do
    %{
      "id" => to_string(task.id),
      "title" => task.title || "",
      "description" => task.description || "",
      "level" => task.level || "",
      "tags" => task.tags || [],
      "worktree" => Task.workspace_worktree(task) || ""
    }
    |> Map.merge(group_sections_by_type(task.sections))
    |> Map.put("code_refs", build_code_refs_list(task.code_refs))
  end

  @doc """
  Builds the execution context: previous output, run counts, duration, history,
  and handoff. Nil values are dropped so they don't pollute templates.
  """
  @spec build_execution_context(map()) :: map()
  def build_execution_context(execution_data) when is_map(execution_data) do
    %{
      "run_count" => execution_data[:run_count] || 0,
      "completed_count" => execution_data[:completed_count] || 0,
      "failed_count" => execution_data[:failed_count] || 0,
      "duration_ms" => execution_data[:duration_ms],
      "history" => build_history_list(execution_data[:history] || []),
      "handoff" => execution_data[:handoff]
    }
    |> reject_nil_values()
    |> put_previous_output(execution_data[:previous])
  end

  def build_execution_context(_), do: %{}

  defp string_keyed_map(map) when is_map(map) and not is_struct(map), do: map
  defp string_keyed_map(_), do: %{}

  defp build_named_step_outputs(history) when is_list(history) do
    Enum.reduce(history, %{}, fn execution, outputs ->
      step_name = execution[:step_name]

      if is_binary(step_name) and execution[:status] == "completed" and
           not Map.has_key?(outputs, step_name) do
        Map.put(outputs, step_name, named_step_output(execution))
      else
        outputs
      end
    end)
  end

  defp build_named_step_outputs(_), do: %{}

  defp named_step_output(execution) do
    %{"output" => Map.get(execution, :typed_output, execution[:output])}
  end

  @doc """
  Builds the workflow context: name, current step name/goal, step count, and
  (when present) the step's output schema.
  """
  @spec build_workflow_context(
          Sacrum.Repo.Schemas.WorkflowStep.t() | nil,
          Sacrum.Repo.Schemas.Task.t()
        ) :: map()
  def build_workflow_context(nil, _task), do: %{}

  def build_workflow_context(workflow_step, task) do
    task_workflow = loaded_assoc(task.workflow)

    case loaded_assoc(workflow_step.workflow) || task_workflow do
      nil ->
        %{}

      workflow ->
        count = count_workflow_steps(workflow, task_workflow)

        context = %{
          "name" => workflow.name || "",
          "current_step" => workflow_step.name || "",
          "current_step_goal" => workflow_step.goal || "",
          "step_count" => count,
          "total_steps" => count
        }

        case WorkflowStep.output_schema(workflow_step) do
          nil -> context
          schema -> Map.put(context, "output_schema", schema)
        end
    end
  end

  defp group_sections_by_type(sections) do
    sections
    |> loaded_collection()
    |> Enum.group_by(
      &Map.get(@section_type_map, &1.section_type, &1.section_type),
      & &1.content
    )
  end

  defp build_code_refs_list(code_refs) do
    code_refs
    |> loaded_collection()
    |> Enum.map(fn ref ->
      reject_nil_values(%{
        "path" => ref.path || "",
        "line_start" => ref.line_start,
        "line_end" => ref.line_end,
        "name" => ref.name || "",
        "description" => ref.description || ""
      })
    end)
  end

  defp loaded_collection(value) when is_list(value), do: value
  defp loaded_collection(_value), do: []

  defp build_history_list(history) when is_list(history) do
    Enum.map(history, fn exec ->
      reject_nil_values(%{
        "step_name" => exec[:step_name] || "",
        "status" => exec[:status] || "",
        "output" => if(is_nil(exec[:output]), do: "", else: exec[:output]),
        "duration_ms" => exec[:duration_ms]
      })
    end)
  end

  defp build_history_list(_), do: []

  defp loaded_assoc(%Ecto.Association.NotLoaded{}), do: nil
  defp loaded_assoc(value), do: value

  defp count_workflow_steps(%{workflow_steps: steps}, _) when is_list(steps), do: length(steps)

  defp count_workflow_steps(%{id: id}, %{id: id, workflow_steps: steps}) when is_list(steps),
    do: length(steps)

  defp count_workflow_steps(_, _), do: 0

  # Missing output differs from an existing JSON null. Liquid still renders
  # an absent optional prompt variable as empty text; typed bindings stay strict.
  defp put_previous_output(context, %{output: output}),
    do: Map.put(context, "previous_output", output)

  defp put_previous_output(context, _missing), do: context

  defp reject_nil_values(map), do: Map.reject(map, fn {_k, v} -> v == nil end)
end
