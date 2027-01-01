Code.require_file("fleet.exs", __DIR__)

defmodule Sacrum.Rehearsal.UpgradeTest do
  @moduledoc """
  Upgrades and rolls back a populated database around running trees.
  Run it with `scripts/rehearse`, which supplies a database of its own.
  See "Upgrade and downgrade rehearsal" in docs/testing.md.
  """

  use ExUnit.Case, async: false
  use ExUnitProperties

  import Sacrum.OrchestratorFixtures
  import Sacrum.Rehearsal.Fleet

  alias Phoenix.Socket.Message
  alias Sacrum.{Accounts, Release, Repo}
  alias Sacrum.Repo.Schemas.User
  alias Sacrum.Repo.TaskRuns

  @moduletag timeout: 120_000

  # The first migration of the location work, and the one that added tree policy.
  @locations 20_261_230_160_352
  @distributed 20_261_230_190_053

  setup_all do
    use_disposable_database!()

    conflicts = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, conflicts) end)
  end

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)
    distribute(false)

    # A failed case leaves its rows behind.
    Repo.delete_all(User)
    :ok
  end

  test "legacy and distributed trees keep their work through upgrade, refusal and rollback" do
    world = world()

    # A populated database as the release before locations left it.
    finished = start_ticket(world, world.old, nil)
    complete(finished)
    edit_artifact(world, finished)

    legacy = start_tree(world, world.old, [world.old, world.old])
    [accepted, unaccepted] = legacy.tickets
    accept(accepted)

    world = stop_workers(world)
    assert {:ok, _, _} = Release.rollback(Repo, @locations)
    refute "actual_daemon_id" in columns("task_runs")
    old = snapshot()

    # The upgrade changes no existing value and leaves old trees on root affinity.
    Release.migrate()
    assert restrict(snapshot(), old) == old
    assert Enum.all?(snapshot()["task_runs"], &(&1["distributed_tickets"] == false))

    distribute(true)
    world = start_daemons(world)
    assert await_command(world.old, unaccepted.task) == unaccepted.execution
    accept(unaccepted)
    recover()

    tree = start_tree(world, world.a, [world.a, world.b])
    Enum.each(tree.tickets, &accept/1)
    assert owners(tree) == [world.a.id, world.b.id]
    assert owners(legacy) == [world.old.id, world.old.id]

    # Neither the setting nor the active tree can be bypassed, and nothing changes.
    before = {snapshot(), versions()}
    assert_refused("distributed_admissions_enabled")
    distribute(false)
    assert_refused("distributed_runs_active")
    assert {snapshot(), versions()} == before

    [on_a, on_b] = tree.tickets
    complete(on_a)
    assert_refused("distributed_runs_active")
    complete(on_b)
    await(fn -> Repo.reload!(tree.run).status == :completed end)

    edit_artifact(world, on_a)

    # Drained. The legacy tree is still running and does not block the retry.
    assert TaskRuns.check_placement_downgrade() == :ok
    assert Enum.map(legacy.tickets, &run(&1).status) == [:executing, :executing]
    assert owners(tree) == [world.a.id, world.b.id]

    world = stop_workers(world)
    drained = snapshot()
    assert {:ok, _, _} = Release.rollback(Repo, @locations)
    rolled_back = snapshot()
    assert rolled_back == restrict(drained, rolled_back)

    # Dropping the columns is what loses evidence, so a downgrade keeps them.
    Release.migrate()
    reapplied = snapshot()
    assert restrict(reapplied, rolled_back) == rolled_back
    assert owners(tree) == [nil, nil]
    assert length(drained["artifact_revisions"]) == 1
    assert reapplied["artifact_revisions"] == []
    assert Enum.all?(reapplied["daemons"], &is_nil(&1["location_id"]))

    # The daemon finishes its commands under the credential and IDs it always had.
    world = start_daemons(world)
    recover()
    Enum.each(legacy.tickets, &complete/1)
    await(fn -> Repo.reload!(legacy.run).status == :completed end)

    for ticket <- [finished | legacy.tickets ++ tree.tickets],
        do: assert([ticket.execution] == work_executions(ticket))

    refute_received %Message{event: "run_step"}
    stop_workers(world)
  end

  property "generated histories keep every existing value across rollback and upgrade" do
    check all(runs <- list_of(run_spec(), min_length: 1, max_length: 8), max_runs: 6) do
      user = create_user()

      try do
        populate(user, runs)
        assert {:ok, _, _} = Release.rollback(Repo, @locations)
        old = snapshot()

        Release.migrate()
        assert restrict(snapshot(), old) == old

        # The oracle is the generated input, so a loss in both snapshots shows.
        assert Enum.frequencies_by(old["task_runs"], & &1["status"]) ==
                 Enum.frequencies_by(runs, &to_string(&1.status))

        assert old["artifacts"] |> Enum.map(& &1["body"]) |> Enum.sort() ==
                 runs |> Enum.flat_map(&Enum.take(&1.bodies, -1)) |> Enum.sort()
      after
        Repo.delete!(user)
      end
    end
  end

  # Generated populations

  defp run_spec do
    fixed_map(%{
      status: member_of(Sacrum.TaskRuns.Status.values()),
      child: boolean(),
      bodies: list_of(string(:alphanumeric, min_length: 1), max_length: 3)
    })
  end

  defp populate(user, specs) do
    project = create_project(user)
    workflow = create_workflow(user, project)
    step = create_step(user, workflow, %{})

    Enum.reduce(specs, nil, fn spec, root ->
      task = create_task(user, project, workflow)

      lineage =
        if spec.child && root,
          do: %{parent_task_run_id: root.id, root_task_run_id: root.id},
          else: %{}

      run = create_task_run(user, task, Map.put(lineage, :status, spec.status))
      create_step_execution(user, task, workflow, step, %{"task_run_id" => run.id})
      write_artifact(user, task, spec.bodies)
      root || run
    end)
  end

  defp write_artifact(_user, _task, []), do: :ok

  defp write_artifact(user, task, [first | edits]) do
    {:ok, %{artifact: artifact}} =
      Accounts.Artifacts.create_and_link(
        user.id,
        task.project_id,
        %{filename: "result.txt", body: first},
        %{subject_type: "task", subject_id: task.id, logical_name: "result"}
      )

    for body <- edits,
        do: {:ok, _} = Accounts.Artifacts.update(user.id, artifact.id, %{body: body})
  end

  # Database state

  defp snapshot do
    for table <- tables(), into: %{} do
      %{rows: rows} = Repo.query!(~s[SELECT to_jsonb(t) FROM "#{table}" t])
      {table, rows |> List.flatten() |> Enum.sort()}
    end
  end

  # Keeps only the tables and columns that `reference` has.
  defp restrict(snapshot, reference) do
    Map.new(reference, fn {table, rows} ->
      kept = rows |> List.first(%{}) |> Map.keys()
      {table, snapshot |> Map.fetch!(table) |> Enum.map(&Map.take(&1, kept)) |> Enum.sort()}
    end)
  end

  defp tables do
    %{rows: rows} =
      Repo.query!("""
      SELECT table_name FROM information_schema.tables
      WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
        AND table_name <> 'schema_migrations'
      """)

    List.flatten(rows)
  end

  defp columns(table) do
    %{rows: rows} =
      Repo.query!("SELECT column_name FROM information_schema.columns WHERE table_name = $1", [
        table
      ])

    List.flatten(rows)
  end

  defp versions, do: Ecto.Migrator.migrated_versions(Repo)

  defp assert_refused(reason) do
    for version <- [@distributed, @locations] do
      assert_raise RuntimeError, "rollback to #{version} refused: #{reason}", fn ->
        Release.rollback(Repo, version)
      end
    end
  end
end
