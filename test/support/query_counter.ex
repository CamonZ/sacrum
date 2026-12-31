defmodule Sacrum.QueryCounter do
  @moduledoc """
  Captures the SQL statements `Sacrum.Repo` runs in one process, or in the
  caller and the tasks it starts.
  """

  @event [:sacrum, :repo, :query]

  @doc "Runs `fun` and returns `{result, statements}` for `observed` only, by default the caller."
  @spec capture((-> result), pid()) :: {result, [String.t()]} when result: var
  def capture(fun, observed \\ self()) when is_function(fun, 0) and is_pid(observed) do
    capture_when(fun, fn -> self() == observed end)
  end

  @doc "Like `capture/2`, but also observes tasks started by the caller, such as Absinthe batches."
  @spec capture_with_tasks((-> result)) :: {result, [String.t()]} when result: var
  def capture_with_tasks(fun) when is_function(fun, 0) do
    parent = self()
    capture_when(fun, fn -> parent in [self() | Process.get(:"$callers", [])] end)
  end

  defp capture_when(fun, observed?) do
    handler_id = {__MODULE__, make_ref()}
    parent = self()

    :ok =
      :telemetry.attach(
        handler_id,
        @event,
        fn _event, _measurements, %{query: query}, _config ->
          if observed?.(), do: send(parent, {handler_id, query})
        end,
        nil
      )

    try do
      result = fun.()
      {result, drain(handler_id, [])}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain(handler_id, acc) do
    receive do
      {^handler_id, query} -> drain(handler_id, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
