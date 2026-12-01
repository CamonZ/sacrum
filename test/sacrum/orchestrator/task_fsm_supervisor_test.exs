defmodule Sacrum.Orchestrator.TaskFSMSupervisorTest do
  use ExUnit.Case

  alias Sacrum.Orchestrator.TaskFSMSupervisor

  test "starts and terminates an FSM child" do
    spec = Supervisor.child_spec({Agent, fn -> :ready end}, restart: :temporary)
    {:ok, child} = TaskFSMSupervisor.start_child(spec)
    on_exit(fn -> TaskFSMSupervisor.terminate_child(child) end)

    assert Agent.get(child, & &1) == :ready
    ref = Process.monitor(child)
    assert :ok = TaskFSMSupervisor.terminate_child(child)
    assert_receive {:DOWN, ^ref, :process, ^child, :shutdown}
    assert {:error, :not_found} = TaskFSMSupervisor.terminate_child(child)
  end
end
