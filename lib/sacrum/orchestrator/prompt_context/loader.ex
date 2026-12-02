defmodule Sacrum.Orchestrator.PromptContext.Loader do
  @moduledoc "Loads artifact identities within the task and active run's ownership scope."

  alias Sacrum.Accounts.Artifacts
  alias Sacrum.Repo.Schemas.TaskRun

  @type identity :: %{
          required(:id) => String.t(),
          required(:logical_name) => String.t(),
          optional(atom()) => term()
        }
  @type identities :: %{
          optional(:project) => [identity()],
          optional(:task) => [identity()],
          optional(:task_run) => [identity()],
          optional(:step_history) => [[identity()]]
        }

  @spec load(map()) :: identities()
  def load(task) do
    groups = identities_by_subject(task, nil, [])
    task_namespaces(task, groups)
  end

  @spec load(map(), TaskRun.t() | nil, [map()]) :: identities()
  def load(
        %{id: task_id, user_id: user_id, project_id: project_id} = task,
        %TaskRun{task_id: task_id, user_id: user_id, project_id: project_id, id: run_id},
        history
      )
      when is_list(history) and is_binary(run_id) do
    ids = for %{id: id} <- history, is_binary(id), do: id
    groups = identities_by_subject(task, run_id, ids)

    Map.merge(task_namespaces(task, groups), %{
      task_run: Map.get(groups, {"task_run", run_id}, []),
      step_history: Enum.map(history, &Map.get(groups, {"step_execution", &1[:id]}, []))
    })
  end

  def load(task, _run, _history), do: Map.merge(load(task), %{task_run: [], step_history: []})

  defp task_namespaces(task, groups) do
    %{
      project: Map.get(groups, {"project", task.project_id}, []),
      task: Map.get(groups, {"task", task.id}, [])
    }
  end

  defp identities_by_subject(
         %{id: task_id, project_id: project_id, user_id: user_id},
         run_id,
         ids
       )
       when is_binary(task_id) and is_binary(project_id) and is_binary(user_id) do
    user_id
    |> Artifacts.list_prompt_identities(project_id, task_id, run_id, ids)
    |> Enum.group_by(&{&1.subject_type, &1.subject_id}, &Map.take(&1, [:id, :logical_name]))
  end

  defp identities_by_subject(_, _, _), do: %{}
end
