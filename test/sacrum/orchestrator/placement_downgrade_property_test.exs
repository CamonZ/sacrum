defmodule Sacrum.Orchestrator.PlacementDowngradePropertyTest do
  @moduledoc """
  Compares the downgrade check on two workers with a model of every tree.
  See "Upgrade and downgrade rehearsal" in docs/testing.md.
  """

  use Sacrum.DataCase, async: false
  use ExUnitProperties

  import Sacrum.OrchestratorFixtures, only: [create_project: 1, create_user: 0]

  alias Sacrum.Accounts
  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.Repo.TaskRuns

  @active [:queued, :executing, :waiting, :stopping]
  @terminal [:stopped, :completed, :failed]

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)

    user = create_user()
    %{user: user, project: create_project(user)}
  end

  property "a check passes only when no worker setting or active tree needs distribution", ctx do
    check all(
            settings <- fixed_map(%{a: boolean(), b: boolean()}),
            commands <- list_of(command(), max_length: 20),
            max_runs: 60
          ) do
      Repo.delete_all(TaskRun)

      model = Enum.reduce(commands, %{settings: settings, runs: []}, &run(&1, ctx, &2))

      for worker <- [:a, :b], do: assert_check(worker, model)
    end
  end

  defp command do
    worker = member_of([:a, :b])
    status = member_of(@active ++ @terminal)

    frequency([
      {3, tuple({constant(:root), worker, status})},
      {4, tuple({constant(:child), integer(0..20), status})},
      {4, tuple({constant(:stop), integer(0..20)})},
      {2, tuple({constant(:restart), worker, boolean()})},
      {2, tuple({constant(:check), worker})}
    ])
  end

  defp run({:root, worker, status}, ctx, model) do
    use_worker(worker, model)
    run = insert_run(ctx, %{status: status})

    # The model keeps the policy its worker had when the tree was created.
    entry = %{run: run, root: run.id, distributed: model.settings[worker], status: status}
    %{model | runs: model.runs ++ [entry]}
  end

  defp run({:restart, worker, setting}, _ctx, model),
    do: put_in(model.settings[worker], setting)

  defp run({:check, worker}, _ctx, model) do
    assert_check(worker, model)
    model
  end

  defp run(_command, _ctx, %{runs: []} = model), do: model

  defp run({:child, pick, status}, ctx, model) do
    parent = Enum.at(model.runs, rem(pick, length(model.runs)))
    attrs = %{status: status, parent_task_run_id: parent.run.id, root_task_run_id: parent.root}
    entry = %{parent | run: insert_run(ctx, attrs), status: status}

    %{model | runs: model.runs ++ [entry]}
  end

  defp run({:stop, pick}, _ctx, model) do
    index = rem(pick, length(model.runs))
    entry = Enum.at(model.runs, index)

    if entry.status in @active do
      {:ok, _} = TaskRuns.update(entry.run, %{status: :stopped})
      %{model | runs: List.replace_at(model.runs, index, %{entry | status: :stopped})}
    else
      model
    end
  end

  defp assert_check(worker, model) do
    use_worker(worker, model)

    expected =
      cond do
        model.settings[worker] ->
          {:error, :distributed_admissions_enabled}

        Enum.any?(model.runs, &(&1.distributed and &1.status in @active)) ->
          {:error, :distributed_runs_active}

        true ->
          :ok
      end

    assert TaskRuns.check_placement_downgrade() == expected
  end

  # Both workers share the database, so only the setting differs between them.
  defp use_worker(worker, model),
    do: Application.put_env(:sacrum, :distributed_tickets, model.settings[worker])

  defp insert_run(ctx, attrs) do
    {:ok, task} = Accounts.Tasks.insert(ctx.user.id, ctx.project.id, %{title: "Run"})
    {:ok, run} = Accounts.TaskRuns.insert(ctx.user.id, ctx.project.id, task.id, attrs)
    run
  end
end
