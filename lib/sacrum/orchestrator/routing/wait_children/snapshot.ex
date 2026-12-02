defmodule Sacrum.Orchestrator.Routing.WaitChildren.Snapshot do
  @moduledoc "Builds wait_children output from one loaded set of task and dependency states."

  alias Sacrum.Repo.Schemas.Task

  @type loaded :: %{
          direct_children: [Task.t()],
          descendants: [Task.t()],
          blocked_ids: MapSet.t(binary()),
          parked_ids: MapSet.t(binary())
        }

  @spec build(Task.t(), loaded()) :: map()
  def build(parent, loaded) do
    rows =
      (loaded.direct_children ++ loaded.descendants)
      |> Enum.uniq_by(& &1.id)
      |> Map.new(fn task -> {task.id, row(task, loaded)} end)

    direct = Enum.map(loaded.direct_children, &Map.fetch!(rows, &1.id))
    descendants = Enum.map(loaded.descendants, &Map.fetch!(rows, &1.id))

    %{
      "snapshot_type" => "wait_children_status",
      "parent" => task_identity(parent),
      "counts" =>
        Map.merge(
          counts(direct, "direct", "total_direct_children"),
          counts(descendants, "descendants", "total_descendants")
        ),
      "direct_children" => direct,
      "descendants" => descendants
    }
  end

  defp counts(rows, prefix, total_key) do
    states = Enum.frequencies_by(rows, & &1["state"])

    ~w(done blocked parked in_flight)
    |> Map.new(fn state ->
      {prefix <> "_" <> state, Map.get(states, state, 0)}
    end)
    |> Map.put(total_key, length(rows))
  end

  @spec task_identity(Task.t()) :: map()
  defp task_identity(task) do
    %{
      "id" => task.id,
      "title" => task.title,
      "level" => task.level
    }
  end

  defp row(task, loaded) do
    parked = MapSet.member?(loaded.parked_ids, task.id)
    blocked = MapSet.member?(loaded.blocked_ids, task.id)
    completed = not is_nil(task.completed_at)

    %{
      "id" => task.id,
      "title" => task.title,
      "level" => task.level,
      "parent_id" => task.parent_id || "",
      "workflow" => workflow_name(task),
      "step" => step_name(task),
      "status" => task.status,
      "completed" => completed,
      "parked" => parked,
      "blocked" => blocked,
      "state" => child_state(completed, blocked, parked),
      "completed_at" => timestamp(task.completed_at),
      "updated_at" => timestamp(task.updated_at)
    }
  end

  defp child_state(true, _blocked, false), do: "done"
  defp child_state(_completed, true, _parked), do: "blocked"
  defp child_state(_completed, _blocked, true), do: "parked"
  defp child_state(false, false, false), do: "in_flight"

  defp workflow_name(%{workflow: %{name: name}}) when is_binary(name), do: name
  defp workflow_name(_task), do: ""

  defp step_name(%{current_step: %{name: name}}) when is_binary(name), do: name
  defp step_name(_task), do: ""

  defp timestamp(nil), do: ""
  defp timestamp(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp timestamp(%NaiveDateTime{} = datetime), do: NaiveDateTime.to_iso8601(datetime)
end
