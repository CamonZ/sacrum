Code.require_file("fleet.exs", __DIR__)

defmodule Sacrum.Rehearsal.PreviousReleaseTest do
  @moduledoc """
  Hands a populated database from this release to the last one without tree
  policy. `scripts/rehearse-previous` runs each phase under its own code.
  """

  use ExUnit.Case, async: false

  import Sacrum.OrchestratorFixtures, only: [executions_for_task: 1]
  import Sacrum.Rehearsal.Fleet

  alias Phoenix.Socket.Message
  alias Sacrum.Orchestrator.TaskRunPlacement
  alias Sacrum.{Peers, Repo}
  alias Sacrum.Repo.Schemas.{Task, TaskRun}

  @moduletag timeout: 60_000

  setup_all do
    use_disposable_database!()
    %{handoff: System.fetch_env!("REHEARSAL_HANDOFF")}
  end

  @tag :leave
  test "the current release leaves a legacy, a drained and an active tree", ctx do
    world = world()
    distribute(false)
    legacy = start_tree(world, world.old, [world.old])
    Enum.each(legacy.tickets, &accept/1)

    distribute(true)
    drained = start_tree(world, world.a, [world.a, world.b])
    Enum.each(drained.tickets, &complete/1)
    await(fn -> Repo.reload!(drained.run).status == :completed end)

    active = start_tree(world, world.a, [world.b])
    Enum.each(active.tickets, &accept/1)

    # Peers hold live channels, which do not outlive this release.
    trees =
      for tree <- [legacy, drained, active],
          do: %{
            run: tree.run.id,
            tickets: Enum.map(tree.tickets, &%{&1 | peer: %{&1.peer | channel: nil}})
          }

    peers = Enum.uniq(for tree <- trees, ticket <- tree.tickets, do: ticket.peer)
    File.write!(ctx.handoff, :erlang.term_to_binary({trees, peers, rows(Enum.at(trees, 1))}))
  end

  @tag :recover
  test "the previous release finishes legacy work but cannot own the active tree", ctx do
    {[legacy, drained, active], peers, evidence} =
      ctx.handoff |> File.read!() |> :erlang.binary_to_term()

    # The same credentials still authenticate.
    Enum.each(peers, &Peers.online/1)
    recover()

    Enum.each(legacy.tickets, &complete/1)
    await(fn -> Repo.get!(TaskRun, legacy.run).status == :completed end)
    assert rows(drained) == evidence

    # The active ticket belongs to daemon b. This release only knows the root's.
    [%{peer: %{id: b}, execution: execution} = ticket] = active.tickets
    recover()

    assert {:error, {:child_daemon_conflict, ^b, _}} =
             TaskRunPlacement.resolve_admission_options(
               Repo.get!(Task, ticket.task),
               run(ticket)
             )

    Peers.report_execution(
      ticket.peer,
      execution,
      "completed",
      Jason.encode!(%{ticket: ticket.task})
    )

    # The result is stored, yet no scan can advance the run past it.
    for _ <- 1..20, do: recover()
    assert [%{id: ^execution, status: "completed"}] = executions_for_task(ticket.task)
    assert {run(ticket).status, Repo.get!(TaskRun, active.run).status} == {:executing, :waiting}
    refute_received %Message{event: "run_step"}
  end

  @tag :resume
  test "returning to the current release finishes the stranded tree", ctx do
    {[_, drained, active], peers, evidence} =
      ctx.handoff |> File.read!() |> :erlang.binary_to_term()

    distribute(false)
    Enum.each(peers, &Peers.online/1)
    await(fn -> Repo.get!(TaskRun, active.run).status == :completed end)

    [ticket] = active.tickets
    assert work_executions(ticket) == [ticket.execution]
    assert run(ticket).actual_daemon_id == ticket.peer.id
    assert rows(drained) == evidence
    refute_received %Message{event: "run_step"}
  end

  # Ownership, history, credentials and artifacts of a finished tree.
  defp rows(tree) do
    ids = [tree.run | Enum.map(tree.tickets, &run(&1).id)]
    tasks = Enum.map(tree.tickets, & &1.task)
    daemons = Enum.map(tree.tickets, & &1.peer.id)

    linked = "id IN (SELECT artifact_id FROM artifact_links WHERE subject_id = ANY($1))"

    for {table, condition, values} <- [
          {"task_runs", "id = ANY($1)", ids},
          {"step_executions", "task_run_id = ANY($1)", ids},
          {"artifacts", linked, tasks},
          {"daemon_credentials", "daemon_id = ANY($1)", daemons}
        ] do
      %{rows: rows} =
        Repo.query!("SELECT to_jsonb(t) FROM #{table} t WHERE #{condition}", [
          Enum.map(values, &Ecto.UUID.dump!/1)
        ])

      assert rows != []
      {table, Enum.sort(rows)}
    end
  end
end
