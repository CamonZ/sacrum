defmodule Sacrum.Orchestrator.TaskOrchestrator.Effects do
  @moduledoc "Executes post-commit notifications and releases resources held by a workflow visit."
  alias Sacrum.Orchestrator.{ExecutionEvents, ExecutionPool, Scheduler}
  alias Sacrum.Orchestrator.Routing.WaitChildren

  @spec run(list()) :: :ok
  def run(effects), do: Enum.each(effects, &execute/1)

  defp execute({:release_slot, id}), do: ExecutionPool.release_slot(id)
  defp execute({:unsubscribe, id}), do: ExecutionEvents.unsubscribe(id)
  defp execute({:schedule_children, children}), do: WaitChildren.schedule_children(children)

  defp execute({:notify_task_completed, id}),
    do: Scheduler.notify_task_completed(id, %{status: "completed"})
end
