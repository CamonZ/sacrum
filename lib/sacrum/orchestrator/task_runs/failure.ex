defmodule Sacrum.Orchestrator.TaskRuns.Failure do
  @moduledoc """
  Failure state changes and generic outcome metadata for durable TaskRuns.
  """

  alias Sacrum.Orchestrator.TaskRuns.StateTransitions
  alias Sacrum.Repo.Schemas.TaskRun

  @spec mark_if_active(binary() | TaskRun.t(), term(), map()) ::
          {:ok, TaskRun.t()} | {:ok, :unchanged} | {:error, term()}
  def mark_if_active(task_run_or_id, reason, context \\ %{})

  def mark_if_active(%TaskRun{id: id}, reason, context), do: mark_if_active(id, reason, context)

  def mark_if_active(id, reason, context) when is_binary(id) and is_map(context) do
    StateTransitions.transition_if_stoppable(id, &changeset(&1, reason, context))
  end

  @spec changeset(TaskRun.t(), term(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def changeset(%TaskRun{} = task_run, reason, context, now \\ DateTime.utc_now())
      when is_map(context) do
    StateTransitions.failed_changeset(
      task_run,
      %{
        outcome_kind: outcome_kind(reason),
        outcome_context: outcome_context(reason, context)
      },
      now
    )
  end

  @spec outcome_context(term(), map()) :: map()
  defp outcome_context(reason, context) do
    context
    |> stringify_context()
    |> Map.put_new("reason", reason_text(reason))
  end

  @spec outcome_kind(term()) :: String.t()
  defp outcome_kind({kind, _reason}) when is_atom(kind), do: Atom.to_string(kind)
  defp outcome_kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp outcome_kind(_reason), do: "orchestrator_failure"

  @spec reason_text(term()) :: String.t()
  defp reason_text({_kind, reason}), do: reason_text(reason)
  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(reason), do: inspect(reason)

  @spec stringify_context(map()) :: map()
  defp stringify_context(context) do
    Map.new(context, fn {key, value} -> {to_string(key), value} end)
  end
end
