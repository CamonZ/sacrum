defmodule Sacrum.Accounts.TaskParentModelTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts.{Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Repo.Tasks, as: TasksRepo
  alias Sacrum.Repo.Users

  @cycle_error "would create a circular parent"

  setup do
    {:ok, user} =
      Users.insert(%{
        email: "parent-model@example.com",
        username: "parent_model",
        password: "password123"
      })

    %{user: user}
  end

  property "parent writes follow a forest model after every command", %{user: user} do
    slots = integer(1..5)
    parents = one_of([constant(nil), slots])

    commands =
      one_of([
        tuple({constant(:create), slots, parents}),
        tuple({constant(:set), slots, parents})
      ])

    check all(sequence <- list_of(commands, min_length: 1, max_length: 35), max_runs: 60) do
      project = project(user)

      prefix = [{:create, 1, nil}, {:create, 2, 1}, {:set, 1, 2}, {:set, 2, nil}]

      Enum.reduce(prefix ++ sequence, {%{}, %{}}, fn command, state ->
        {ids, forest} = next_state(command, project, state)

        stored =
          Repo.all(
            from t in Task,
              where: t.project_id == ^project.id,
              select: {t.id, t.parent_id}
          )
          |> Map.new()

        expected = Map.new(forest, fn {slot, parent} -> {Map.fetch!(ids, slot), ids[parent]} end)
        assert stored == expected
        assert acyclic?(stored)
        {ids, forest}
      end)
    end
  end

  test "rejects self and grandchild assignments and accepts an unrelated parent", %{user: user} do
    project = project(user)
    {:ok, root} = Tasks.insert(project, %{title: "Root"})
    {:ok, child} = Tasks.insert(project, %{title: "Child", parent_id: root.id})
    {:ok, grandchild} = Tasks.insert(project, %{title: "Grandchild", parent_id: child.id})
    {:ok, unrelated} = Tasks.insert(project, %{title: "Unrelated"})

    assert_cycle_error(Tasks.update(root, %{parent_id: root.id}))
    assert_cycle_error(Tasks.update(root, %{parent_id: grandchild.id}))
    assert_cycle_error(TasksRepo.update(Task.update_changeset(root, %{parent_id: grandchild.id})))
    assert {:ok, %{parent_id: parent_id}} = Tasks.update(root, %{parent_id: unrelated.id})
    assert parent_id == unrelated.id
  end

  test "rejects a self-parent on insert with a preassigned ID", %{user: user} do
    project = project(user)
    id = Ecto.UUID.generate()
    task = %Task{id: id, project_id: project.id, user_id: user.id}

    assert_cycle_error(
      TasksRepo.insert(
        Task.create_changeset(task, %{title: "Self-parent", parent_id: String.upcase(id)})
      )
    )

    refute Repo.get(Task, id)
  end

  defp next_state({:create, slot, parent}, project, {ids, forest}) do
    if Map.has_key?(ids, slot) do
      {ids, forest}
    else
      parent = if Map.has_key?(ids, parent), do: parent
      {:ok, task} = Tasks.insert(project, %{title: "Task #{slot}", parent_id: ids[parent]})
      {Map.put(ids, slot, task.id), Map.put(forest, slot, parent)}
    end
  end

  defp next_state({:set, slot, parent}, _project, {ids, forest} = state) do
    if Map.has_key?(ids, slot) and (is_nil(parent) or Map.has_key?(ids, parent)) do
      proposed = Map.put(forest, slot, parent)
      task = Repo.get!(Task, Map.fetch!(ids, slot))
      result = Tasks.update(task, %{parent_id: ids[parent]})

      if acyclic?(proposed) do
        assert {:ok, _task} = result
        {ids, proposed}
      else
        assert_cycle_error(result)
        state
      end
    else
      state
    end
  end

  # Strip roots repeatedly. A nonempty remainder with no roots contains a cycle.
  defp acyclic?(graph) when map_size(graph) == 0, do: true

  defp acyclic?(graph) do
    remainder = Map.filter(graph, fn {_id, parent} -> Map.has_key?(graph, parent) end)
    map_size(remainder) < map_size(graph) and acyclic?(remainder)
  end

  defp assert_cycle_error(result) do
    assert {:error, changeset} = result
    assert %{parent_id: [@cycle_error]} = errors_on(changeset)
  end

  defp project(user) do
    suffix = System.unique_integer([:positive])
    {:ok, project} = Projects.insert(user.id, %{name: "Parent model #{suffix}"})
    project
  end
end
