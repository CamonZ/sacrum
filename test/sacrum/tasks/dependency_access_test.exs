defmodule Sacrum.Tasks.DependencyAccessTest do
  @moduledoc "Which machines a dependent can use, and what the owner may declare."
  use Sacrum.DataCase, async: false
  use ExUnitProperties

  import Sacrum.OrchestratorFixtures

  alias Sacrum.{Accounts, Peers}
  alias Sacrum.Orchestrator.ExecutionDispatcher
  alias Sacrum.Repo.ProjectLocations
  alias Sacrum.Repo.Schemas.TaskDependency
  alias Sacrum.Tasks.Placement

  @revisions for digit <- ~w(b c), do: String.duplicate(digit, 40)

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)
    Application.put_env(:sacrum, :distributed_tickets, true)

    user = create_user()
    project = create_project(user)
    {workflow, [step | _]} = linear_workflow_fixture(user, project, [%{"name" => "Work"}])

    machines =
      for _ <- 1..2 do
        peer = Peers.enroll(user.id)
        {:ok, _} = ProjectLocations.set(user.id, project.id, peer.location_id, true)
        Peers.online(peer)
      end

    %{user: user, project: project, workflow: workflow, step: step, machines: machines}
  end

  # A blocker is the input it declares, the machines that worked on it and its publication.
  property "a machine is chosen exactly when it can access every input", ctx do
    blocker =
      fixed_map(%{
        input: member_of([:source, :control, :artifact]),
        attached?: boolean(),
        workers: subset([0, 1]),
        published: subset(@revisions)
      })

    check all(
            blockers <- list_of(blocker, max_length: 3),
            readable <- list_of(subset(@revisions), length: 2),
            capabilities? <- boolean(),
            max_runs: 60
          ) do
      {:ok, _} =
        Accounts.Projects.update(Repo.reload!(ctx.project), %{
          require_capabilities: capabilities?
        })

      for {machine, revisions} <- Enum.zip(ctx.machines, readable),
          do: Peers.report_revisions(machine, ctx.project.id, revisions)

      dependent = task(ctx)
      for blocker <- blockers, do: arrange(ctx, dependent, blocker)

      expected =
        for {machine, index} <- Enum.with_index(ctx.machines),
            Enum.all?(blockers, &accessible?(&1, index, Enum.at(readable, index))),
            into: MapSet.new(),
            do: machine.id

      explained = Placement.explain(dependent)
      assert MapSet.new(for d <- explained, d.reason == nil, do: d.daemon.id) == expected

      for %{reason: reason, unmet: unmet} <- explained, reason != nil do
        assert reason == :dependency_inputs_unavailable
        assert unmet != []
      end

      for machine <- ctx.machines do
        allowed? = match?({:ok, _}, Placement.execution_daemon(dependent, machine.id))
        assert allowed? == machine.id in expected
      end

      case Placement.select_connected_daemon(dependent) do
        {:ok, daemon} ->
          assert daemon.id in expected

        {:error, {:dependency_inputs_unavailable, [_ | _]}} ->
          assert MapSet.size(expected) == 0
      end
    end
  end

  defp subset([a, b]), do: member_of([[], [a], [b], [a, b]])

  defp accessible?(%{input: :control}, _, _), do: true
  defp accessible?(%{input: :artifact, attached?: attached?}, _, _), do: attached?

  defp accessible?(%{published: [], workers: workers}, index, _),
    do: workers == [] or workers == [index]

  defp accessible?(%{published: published}, _, readable), do: published -- readable == []

  # Each worker finished one child, so one blocker can have work on both machines.
  defp arrange(ctx, dependent, blocker) do
    done = task(ctx)

    for index <- blocker.workers do
      machine = Enum.at(ctx.machines, index)
      worked(ctx, task(ctx, %{parent_id: done.id, workspace: %{daemon_id: machine.id}}))
    end

    if blocker.attached? do
      {:ok, _} =
        Accounts.Artifacts.create_and_link(
          ctx.user.id,
          ctx.project.id,
          %{filename: "out", body: "out"},
          %{subject_type: "task", subject_id: done.id, logical_name: "out"}
        )
    end

    {:ok, _} = publish(ctx, done, blocker.published)
    finish(done)
    {:ok, _} = Accounts.Tasks.add_dependency(dependent, done)
    name = if blocker.input == :artifact, do: %{artifact_name: "out"}, else: %{}
    {:ok, _} = put_input(ctx, dependent, done, Map.put(name, :input, blocker.input))
  end

  describe "where unpublished work is" do
    test "follows the latest run and ignores commands that no daemon accepted", ctx do
      [first, second] = ctx.machines
      done = task(ctx, %{workspace: %{daemon_id: first.id}})
      worked(ctx, done)

      {:ok, moved} =
        Accounts.Tasks.update(done, %{
          workspace: %{daemon_id: second.id, worktree_path: "/work"}
        })

      unaccepted = worked(ctx, moved, "started")
      finish(done)
      dependent = task(ctx)
      {:ok, _} = Accounts.Tasks.add_dependency(dependent, done)
      assert {:ok, %{id: id}} = Placement.select_connected_daemon(dependent)
      assert id == first.id

      Repo.update!(Ecto.Changeset.change(unaccepted, status: "completed"))
      assert {:ok, %{id: id}} = Placement.select_connected_daemon(dependent)
      assert id == second.id
    end

    property "is on the machine of the last accepted attempt", ctx do
      attempt =
        {member_of([0, 1]), member_of([:undelivered, "started", "completed", "failed"])}

      check all(attempts <- list_of(attempt, max_length: 4), max_runs: 40) do
        done = task(ctx)
        for {index, result} <- attempts, do: attempt(ctx, done, index, result)
        finish(done)
        dependent = task(ctx)
        {:ok, _} = Accounts.Tasks.add_dependency(dependent, done)

        accepted = for {index, result} <- attempts, result in ["completed", "failed"], do: index
        producer = List.last(accepted)

        for {machine, index} <- Enum.with_index(ctx.machines) do
          allowed? = match?({:ok, _}, Placement.execution_daemon(dependent, machine.id))
          assert allowed? == producer in [nil, index]
        end
      end
    end

    test "stays out of reach of a dependent whose command was not delivered", ctx do
      [_, second] = ctx.machines
      done = task(ctx)
      attempt(ctx, done, 0, "completed")
      finish(done)
      dependent = task(ctx)
      {:ok, _} = Accounts.Tasks.add_dependency(dependent, done)
      assert %{delivery_failed: true} = undelivered = attempt(ctx, dependent, 1, :undelivered)

      refused = {:error, {:dependency_inputs_unavailable, [unpublished(ctx, done)]}}
      assert Placement.execution_daemon(dependent, second.id) == refused

      # Even while the run that holds the attempt is active.
      {:ok, run} =
        Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, dependent.id, %{status: :executing})

      Repo.update!(Ecto.Changeset.change(undelivered, task_run_id: run.id))
      assert Placement.execution_daemon(dependent, second.id) == refused

      create_step_execution(ctx.user, dependent, ctx.workflow, ctx.step, %{
        "task_run_id" => run.id,
        "status" => "failed"
      })

      assert {:ok, _} = Placement.execution_daemon(dependent, second.id)
    end

    test "is unknown, not assumed, when a finished run recorded no machine", ctx do
      done = task(ctx)
      worked(ctx, done)
      finish(done)
      dependent = task(ctx)
      {:ok, _} = Accounts.Tasks.add_dependency(dependent, done)

      assert {:error, {:dependency_inputs_unavailable, [unmet]}} =
               Placement.select_connected_daemon(dependent)

      assert unmet == "task:#{done.id} unpublished work (on an unknown location)"
    end
  end

  test "expired evidence proves nothing", ctx do
    [machine, _] = ctx.machines
    [revision | _] = @revisions
    done = task(ctx)
    {:ok, _} = publish(ctx, done, [revision])
    finish(done)
    dependent = task(ctx)
    {:ok, _} = Accounts.Tasks.add_dependency(dependent, done)

    Peers.report_revisions(machine, ctx.project.id, [revision])
    assert {:ok, _} = Placement.execution_daemon(dependent, machine.id)

    :sys.replace_state(machine.channel.channel_pid, fn state ->
      metrics = Sacrum.DaemonConnectionRegistry.metrics(machine.id)
      expired = update_in(metrics.revisions.expires_at, &DateTime.add(&1, -90))
      Sacrum.DaemonConnectionRegistry.update_metrics(machine.id, expired)
      state
    end)

    assert Placement.execution_daemon(dependent, machine.id) ==
             {:error,
              {:dependency_inputs_unavailable, ["task:#{done.id} revision:#{revision} (stale)"]}}
  end

  describe "declarations" do
    test "need a name exactly for artifacts, also in the database", ctx do
      {dependent, blocker} = dependency(ctx)

      for _ <- 1..2 do
        assert {:ok, %{artifact_name: "out"}} = put(ctx, dependent, blocker, :artifact, "out")
      end

      assert {:ok, %{artifact_name: nil}} = put(ctx, dependent, blocker, :control)

      for {input, name} <- [{:artifact, nil}, {:artifact, " "}, {:source, "out"}] do
        assert {:error, changeset} = put(ctx, dependent, blocker, input, name)
        assert %{artifact_name: [_]} = errors_on(changeset)
      end

      assert_raise Postgrex.Error, ~r/input_is_complete/, fn ->
        Repo.update_all(TaskDependency, set: [input: :artifact])
      end
    end

    test "accept only full commit IDs and replace the earlier ones", ctx do
      task = task(ctx)
      assert {:ok, _} = publish(ctx, task, @revisions)

      for invalid <- [["HEAD"], ["abc123"], [String.duplicate("B", 40)], ["/tmp/work"]] do
        assert {:error, changeset} = publish(ctx, task, invalid)
        assert %{published_revisions: [_]} = errors_on(changeset)
      end

      assert {:ok, %{published_revisions: []}} = publish(ctx, task, [])
    end

    test "of another account look missing", ctx do
      {dependent, blocker} = dependency(ctx)
      other = %{ctx | user: create_user()}
      assert publish(other, blocker, @revisions) == {:error, :not_found}
      assert put(other, dependent, blocker, :control) == {:error, :not_found}

      assert Accounts.DependencyInputs.by_task(other.user.id, [dependent.id]) == %{}
      assert Accounts.DependencyInputs.required_revisions(other.user.id, [ctx.project.id]) == %{}
      assert Repo.reload!(blocker).published_revisions == []
    end

    test "are listed on the task, with source as the default", ctx do
      {dependent, blocker} = dependency(ctx)

      query = """
      { task(id: "#{dependent.id}") { dependencyInputs { dependsOnId input artifactName } } }
      """

      assert {:ok, %{data: %{"task" => %{"dependencyInputs" => [row]}}}} =
               Absinthe.run(query, SacrumWeb.Graphql.Schema, context: %{current_user: ctx.user})

      assert row == %{"dependsOnId" => blocker.id, "input" => "SOURCE", "artifactName" => nil}
    end
  end

  defp dependency(ctx) do
    {dependent, blocker} = {task(ctx), task(ctx)}
    {:ok, _} = Accounts.Tasks.add_dependency(dependent, blocker)
    {dependent, blocker}
  end

  defp task(ctx, attrs \\ %{}) do
    {:ok, task} =
      Accounts.Tasks.insert(ctx.user.id, ctx.project.id, Map.put(attrs, :title, "Task"))

    task
  end

  # A root run records its task's machine, as admission would.
  defp worked(ctx, task, status \\ "completed") do
    {:ok, run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, task.id, %{status: :completed})

    create_step_execution(ctx.user, task, ctx.workflow, ctx.step, %{
      "task_run_id" => run.id,
      "status" => status
    })
  end

  defp attempt(ctx, task, index, result) do
    machine = Enum.at(ctx.machines, index)

    {:ok, task} =
      Accounts.Tasks.update(Repo.reload!(task), %{
        workspace: %{daemon_id: machine.id, worktree_path: "/work"}
      })

    if result == :undelivered, do: undelivered(ctx, task), else: worked(ctx, task, result)
  end

  # Delivery fails because the workspace is gone once the command is sent.
  defp undelivered(ctx, task) do
    {:ok, run} =
      Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, task.id, %{status: :executing})

    execution =
      create_step_execution(ctx.user, task, ctx.workflow, ctx.step, %{
        "task_run_id" => run.id,
        "status" => "started"
      })

    run = Repo.update!(Ecto.Changeset.change(run, latest_step_execution_id: execution.id))
    task = %{task | workspace: nil}

    assert {:failed_run, :workspace_required} =
             ExecutionDispatcher.deliver(:dispatch, task, ctx.step, execution, run)

    Repo.reload!(execution)
  end

  defp unpublished(ctx, task) do
    "task:#{task.id} unpublished work (on location #{hd(ctx.machines).location_id})"
  end

  defp finish(task),
    do: Repo.update!(Ecto.Changeset.change(Repo.reload!(task), completed_at: DateTime.utc_now()))

  defp publish(ctx, task, revisions),
    do: Accounts.DependencyInputs.publish(ctx.user.id, task.id, revisions)

  defp put(ctx, dependent, blocker, input, name \\ nil),
    do: put_input(ctx, dependent, blocker, %{input: input, artifact_name: name})

  defp put_input(ctx, dependent, blocker, attrs),
    do: Accounts.DependencyInputs.put_input(ctx.user.id, dependent.id, blocker.id, attrs)
end
