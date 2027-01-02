defmodule Sacrum.Orchestrator.DefaultTicketPlacementTest do
  @moduledoc """
  The placement policy new trees get from the deployment setting, through real
  orchestration with a Mac epic and tickets on two locations.
  """

  use Sacrum.DataCase, async: false

  import Sacrum.OrchestratorFixtures, only: [executions_for_task: 1]
  import Sacrum.TicketFleet

  alias Phoenix.Socket.Message
  alias Sacrum.Orchestrator.ExecutionPool
  alias Sacrum.Peers
  alias Sacrum.Repo.TaskRuns

  @variable "SACRUM_DISTRIBUTED_TICKETS"

  setup do
    previous = Application.fetch_env!(:sacrum, :distributed_tickets)
    on_exit(fn -> Application.put_env(:sacrum, :distributed_tickets, previous) end)
  end

  describe "the deployment setting" do
    setup do
      previous = System.get_env(@variable)

      on_exit(fn ->
        if previous,
          do: System.put_env(@variable, previous),
          else: System.delete_env(@variable)
      end)
    end

    test "is on when unset and off for every value except true" do
      for {value, expected} <- [
            {nil, true},
            {"true", true},
            {"false", false},
            {"", false},
            {"0", false},
            {"FALSE", false}
          ] do
        System.put_env(%{@variable => value})
        config = Config.Reader.read!("config/runtime.exs", env: :test)
        assert config[:sacrum][:distributed_tickets] == expected, inspect(value)
      end
    end
  end

  describe "a Mac epic" do
    setup do: fleet()

    test "starts a pinned ticket on Omarchy beside its siblings under one limit", ctx do
      unset()
      epic = epic(ctx)

      pinned =
        task(ctx, "ticket", epic, ctx.parent, %{pinned_location_id: ctx.omarchy.location_id})

      nested = task(ctx, "task", pinned, ctx.work)
      siblings = for _ <- 1..2, do: task(ctx, "ticket", epic, ctx.work, on(ctx.mac))

      root = start(ctx, epic, 2)
      assert root.distributed_tickets

      first = await_commands(2)
      recover()
      refute_received %Message{event: "run_step"}
      assert ExecutionPool.pool_status().in_use_by_scope[root.id] == 2

      # A finished command frees the tree's slot for whichever task still waits.
      [{done, _} | _] = Enum.to_list(first)
      complete(ctx, first[done])
      commands = Map.merge(first, await_commands(1))

      assert Map.new(commands, fn {task, {daemon, _}} -> {task, daemon} end) ==
               Map.new([{nested.id, ctx.omarchy.id} | Enum.map(siblings, &{&1.id, ctx.mac.id})])

      assert run(epic).actual_daemon_id == ctx.mac.id
      assert run(pinned).actual_daemon_id == ctx.omarchy.id
      assert run(nested).actual_daemon_id == ctx.omarchy.id

      for {task, command} <- commands, task != done, do: complete(ctx, command)
      await(fn -> Repo.reload!(root).status == :completed end)
      for {task, {_, id}} <- commands, do: assert([%{id: ^id}] = executions_for_task(task))
    end

    test "an unaccepted command returns to its owner after a restart with the setting off", ctx do
      unset()
      epic = epic(ctx)

      ticket =
        task(ctx, "ticket", epic, ctx.work, %{pinned_location_id: ctx.omarchy.location_id})

      root = start(ctx, epic)
      assert %{} = sent = await_commands(1)

      disable()
      omarchy = Peers.disconnect(ctx.omarchy)
      stop_orchestrators(ctx.user)
      omarchy = Peers.online(omarchy)
      assert await_commands(1) == sent

      assert run(ticket).actual_daemon_id == omarchy.id
      assert Repo.reload!(root).distributed_tickets
      assert TaskRuns.check_placement_downgrade() == {:error, :distributed_runs_active}

      complete(%{ctx | omarchy: omarchy}, sent[ticket.id])
      await(fn -> Repo.reload!(root).status == :completed end)
      assert TaskRuns.check_placement_downgrade() == :ok
    end

    test "created with the setting off keeps its tickets there after an upgrade", ctx do
      disable()
      old = epic(ctx)
      pin = %{pinned_location_id: ctx.omarchy.location_id}
      pinned = task(ctx, "ticket", old, ctx.work, pin)
      follower = task(ctx, "ticket", old, ctx.work)
      root = start(ctx, old)
      refute root.distributed_tickets

      assert await_commands(1) |> Map.keys() == [follower.id]
      unset()
      stop_orchestrators(ctx.user)
      recover()
      await(fn -> run(pinned).admission_diagnosis != nil end)

      assert run(pinned).admission_diagnosis.code == "pinned_location_conflict"
      assert executions_for_task(pinned.id) == []
      assert run(follower).actual_daemon_id == ctx.mac.id
      refute Repo.reload!(root).distributed_tickets

      # Only a tree created after the upgrade gets the new policy.
      new = epic(ctx)
      ticket = task(ctx, "ticket", new, ctx.work, pin)
      assert start(ctx, new).distributed_tickets
      await(fn -> run(ticket) && run(ticket).actual_daemon_id == ctx.omarchy.id end)
      assert TaskRuns.check_placement_downgrade() == {:error, :distributed_admissions_enabled}
    end
  end
end
