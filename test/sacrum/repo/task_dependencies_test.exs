defmodule Sacrum.Repo.TaskDependenciesTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Repo.Users
  alias Sacrum.Repo.Projects
  alias Sacrum.Repo.Schemas.TaskDependency
  alias Sacrum.Repo.Tasks
  alias Sacrum.Repo.TaskDependencies

  @valid_user_attrs %{
    email: "test@example.com",
    username: "testuser",
    password: "password123"
  }

  defp setup_project do
    {:ok, user} = Users.insert(unique_user_attrs())
    {:ok, project} = Projects.insert(user, %{name: "Test Project"})
    project
  end

  defp setup_projects(count) do
    first = setup_project()

    others =
      for index <- 2..count do
        {:ok, project} = Projects.insert(first.user_id, %{name: "Project #{index}"})
        project
      end

    [first | others]
  end

  defp unique_user_attrs do
    unique = System.unique_integer([:positive])

    %{
      @valid_user_attrs
      | email: "test-#{unique}@example.com",
        username: "testuser#{unique}"
    }
  end

  defp create_task(project, title) do
    {:ok, task} = Tasks.insert(project, %{title: title})
    task
  end

  describe "add_dependency/2" do
    test "creates dependency between two tasks in same project" do
      project = setup_project()
      task_a = create_task(project, "A")
      task_b = create_task(project, "B")

      assert {:ok, _} = TaskDependencies.add_dependency(task_a, task_b)
    end

    test "creates a dependency between projects of one user without needing source" do
      [p1, p2] = setup_projects(2)
      task_a = create_task(p1, "A")
      task_b = create_task(p2, "B")

      assert {:ok, dependency} = TaskDependencies.add_dependency(task_a, task_b)
      assert dependency.project_id == p1.id
      assert dependency.depends_on_project_id == p2.id
      assert dependency.input == :control
      assert TaskDependencies.find_path(task_a, task_b) == {:ok, [task_a.id, task_b.id]}

      assert {:ok, %{input: :source}} =
               TaskDependencies.add_dependency(task_a, create_task(p1, "C"))
    end

    test "does not find tasks of another user" do
      task_a = setup_project() |> create_task("A")
      task_b = setup_project() |> create_task("B")

      assert {:error, :not_found} = TaskDependencies.add_dependency(task_a, task_b)
    end

    property "accepts exactly the edges that keep the graph across projects acyclic" do
      projects = setup_projects(3)

      check all(
              edges <- list_of({integer(0..5), integer(0..5)}, max_length: 15),
              max_runs: 25
            ) do
        tasks =
          for index <- 0..5,
              do: projects |> Enum.at(rem(index, 3)) |> create_task("Task #{index}")

        # :digraph refuses cycles itself, so the oracle shares no code with the query.
        graph = :digraph.new([:acyclic])
        for index <- 0..5, do: :digraph.add_vertex(graph, index)

        for {from, to} = edge <- Enum.uniq(edges) do
          expected =
            case :digraph.add_edge(graph, edge, from, to, []) do
              ^edge -> :ok
              {:error, {:bad_edge, _}} when from == to -> :self_dependency
              {:error, {:bad_edge, _}} -> :circular_dependency
            end

          case TaskDependencies.add_dependency(Enum.at(tasks, from), Enum.at(tasks, to)) do
            {:ok, _} -> assert expected == :ok
            {:error, reason} -> assert expected == reason
          end
        end

        for {task, index} <- Enum.with_index(tasks) do
          expected = :digraph_utils.reachable_neighbours([index], graph)
          blockers = task |> TaskDependencies.get_blockers() |> Enum.map(& &1.id)

          assert Enum.sort(blockers) ==
                   expected |> Enum.map(&Enum.at(tasks, &1).id) |> Enum.sort()
        end
      end
    end

    test "rejects self-dependency" do
      project = setup_project()
      task = create_task(project, "A")

      assert {:error, :self_dependency} = TaskDependencies.add_dependency(task, task)
    end

    test "rejects circular dependency (A->B->A)" do
      project = setup_project()
      task_a = create_task(project, "A")
      task_b = create_task(project, "B")

      {:ok, _} = TaskDependencies.add_dependency(task_a, task_b)
      assert {:error, :circular_dependency} = TaskDependencies.add_dependency(task_b, task_a)
    end

    test "rejects transitive circular dependency (A->B->C->A)" do
      project = setup_project()
      task_a = create_task(project, "A")
      task_b = create_task(project, "B")
      task_c = create_task(project, "C")

      {:ok, _} = TaskDependencies.add_dependency(task_a, task_b)
      {:ok, _} = TaskDependencies.add_dependency(task_b, task_c)
      assert {:error, :circular_dependency} = TaskDependencies.add_dependency(task_c, task_a)
    end
  end

  describe "task scope constraints" do
    test "maps missing task endpoint failures to task_id" do
      task = setup_project() |> create_task("Task")

      assert {:error, changeset} =
               insert_dependency(%{
                 task_id: Ecto.UUID.generate(),
                 depends_on_id: task.id,
                 project_id: task.project_id,
                 depends_on_project_id: task.project_id,
                 user_id: task.user_id
               })

      assert %{task_id: ["task must belong to the same project and user"]} =
               errors_on(changeset)
    end

    test "maps a cross-project task endpoint failure to task_id" do
      project = setup_project()
      {:ok, other_project} = Projects.insert(project.user_id, %{name: "Other Project"})
      task = create_task(project, "Task")
      other_task = create_task(other_project, "Other Task")

      assert {:error, changeset} =
               insert_dependency(%{
                 task_id: other_task.id,
                 depends_on_id: task.id,
                 project_id: project.id,
                 depends_on_project_id: project.id,
                 user_id: project.user_id
               })

      assert %{task_id: ["task must belong to the same project and user"]} =
               errors_on(changeset)
    end

    test "maps a cross-user task endpoint failure to task_id" do
      project = setup_project()
      other_project = setup_project()
      task = create_task(project, "Task")
      other_task = create_task(other_project, "Other Task")

      assert {:error, changeset} =
               insert_dependency(%{
                 task_id: other_task.id,
                 depends_on_id: task.id,
                 project_id: project.id,
                 depends_on_project_id: project.id,
                 user_id: project.user_id
               })

      assert %{task_id: ["task must belong to the same project and user"]} =
               errors_on(changeset)
    end

    test "maps a missing depends_on endpoint to depends_on_id" do
      task = setup_project() |> create_task("Task")

      assert {:error, changeset} =
               insert_dependency(%{
                 task_id: task.id,
                 depends_on_id: Ecto.UUID.generate(),
                 project_id: task.project_id,
                 depends_on_project_id: task.project_id,
                 user_id: task.user_id
               })

      assert %{depends_on_id: ["dependency task must belong to the same user"]} =
               errors_on(changeset)
    end

    test "maps a depends_on endpoint recorded under the wrong project to depends_on_id" do
      project = setup_project()
      {:ok, other_project} = Projects.insert(project.user_id, %{name: "Other Project"})
      task = create_task(project, "Task")
      other_task = create_task(other_project, "Other Task")

      assert {:error, changeset} =
               insert_dependency(%{
                 task_id: task.id,
                 depends_on_id: other_task.id,
                 project_id: project.id,
                 depends_on_project_id: project.id,
                 user_id: project.user_id
               })

      assert %{depends_on_id: ["dependency task must belong to the same user"]} =
               errors_on(changeset)
    end

    test "maps a cross-user depends_on endpoint failure to depends_on_id" do
      project = setup_project()
      other_project = setup_project()
      task = create_task(project, "Task")
      other_task = create_task(other_project, "Other Task")

      assert {:error, changeset} =
               insert_dependency(%{
                 task_id: task.id,
                 depends_on_id: other_task.id,
                 project_id: project.id,
                 depends_on_project_id: project.id,
                 user_id: project.user_id
               })

      assert %{depends_on_id: ["dependency task must belong to the same user"]} =
               errors_on(changeset)
    end
  end

  describe "get_blockers/1" do
    test "returns transitive blockers" do
      project = setup_project()
      task_a = create_task(project, "A")
      task_b = create_task(project, "B")
      task_c = create_task(project, "C")

      # A depends on B, B depends on C
      {:ok, _} = TaskDependencies.add_dependency(task_a, task_b)
      {:ok, _} = TaskDependencies.add_dependency(task_b, task_c)

      blockers = TaskDependencies.get_blockers(task_a)
      blocker_ids = Enum.map(blockers, & &1.id)
      assert task_b.id in blocker_ids
      assert task_c.id in blocker_ids
    end
  end

  describe "remove_dependency/2" do
    test "removes the dependency link" do
      project = setup_project()
      task_a = create_task(project, "A")
      task_b = create_task(project, "B")

      {:ok, _} = TaskDependencies.add_dependency(task_a, task_b)
      {:ok, _} = TaskDependencies.remove_dependency(task_a, task_b)

      assert TaskDependencies.get_direct_blockers(task_a) == []
    end
  end

  defp insert_dependency(attrs) do
    %TaskDependency{}
    |> TaskDependency.changeset()
    |> Ecto.Changeset.change(attrs)
    |> Sacrum.Repo.insert()
  end
end
