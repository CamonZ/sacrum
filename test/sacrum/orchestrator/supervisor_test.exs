defmodule Sacrum.Orchestrator.SupervisorTest do
  use ExUnit.Case

  alias Sacrum.Orchestrator.{ExecutionPool, Scheduler, TaskFSMSupervisor}

  test "an ExecutionPool crash restarts the scheduler and FSM supervisor" do
    children = [ExecutionPool, Scheduler, TaskFSMSupervisor]

    monitors =
      for child <- children do
        pid = Process.whereis(child)
        assert is_pid(pid)
        {child, pid, Process.monitor(pid)}
      end

    Process.exit(Process.whereis(ExecutionPool), :kill)

    for {_, pid, ref} <- monitors do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2000
    end

    # The supervisor answers after completing the rest_for_one restart.
    restarted = Supervisor.which_children(Sacrum.Orchestrator.Supervisor)

    for {child, original, _} <- monitors do
      assert {^child, replacement, _, _} = List.keyfind(restarted, child, 0)
      assert is_pid(replacement) and replacement != original
      assert Process.whereis(child) == replacement
    end
  end
end
