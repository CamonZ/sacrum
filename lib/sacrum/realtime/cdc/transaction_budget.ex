defmodule Sacrum.Realtime.Cdc.TransactionBudget do
  @moduledoc """
  Bounds how much of one replicated transaction reaches WalEx.

  Row changes are forwarded until the transaction holds more than
  `max_changes` changes or `max_bytes` of tuple data. From then on the
  transaction is skipped: its `Begin` is forwarded again so WalEx discards the
  changes it has accumulated, the remaining changes and the `Commit` are
  dropped, and the commit yields a gap naming the owners of every row the
  transaction touched.

  The budget is pure: `admit/2` maps one decoded message to the actions the
  caller performs, in order.
  """

  alias WalEx.Decoder.Messages.{Begin, Commit, Delete, Insert, Relation, Update}

  @enforce_keys [:max_changes, :max_bytes]
  defstruct [
    :max_changes,
    :max_bytes,
    :begin,
    owner_columns: %{},
    changes: 0,
    bytes: 0,
    user_ids: MapSet.new(),
    skipping?: false
  ]

  @type t :: %__MODULE__{
          max_changes: pos_integer(),
          max_bytes: pos_integer(),
          begin: %Begin{} | nil,
          owner_columns: %{optional(integer()) => non_neg_integer() | nil},
          changes: non_neg_integer(),
          bytes: non_neg_integer(),
          user_ids: MapSet.t(String.t()),
          skipping?: boolean()
        }

  @type gap :: %{
          xid: integer() | nil,
          lsn: term(),
          changes: pos_integer(),
          bytes: non_neg_integer(),
          user_ids: [String.t()]
        }

  @type action :: {:forward, struct()} | {:gap, gap()}

  @spec new(keyword()) :: t()
  def new(limits) do
    %__MODULE__{
      max_changes: Keyword.fetch!(limits, :max_changes),
      max_bytes: Keyword.fetch!(limits, :max_bytes)
    }
  end

  @spec admit(t(), struct()) :: {[action()], t()}
  def admit(%__MODULE__{} = budget, %Begin{} = begin) do
    budget = %{
      budget
      | begin: begin,
        changes: 0,
        bytes: 0,
        user_ids: MapSet.new(),
        skipping?: false
    }

    {[{:forward, begin}], budget}
  end

  def admit(%__MODULE__{} = budget, %Relation{} = relation) do
    owner_column = Enum.find_index(relation.columns, &(&1.name == "user_id"))
    owner_columns = Map.put(budget.owner_columns, relation.id, owner_column)

    {[{:forward, relation}], %{budget | owner_columns: owner_columns}}
  end

  def admit(%__MODULE__{} = budget, %change{} = message)
      when change in [Insert, Update, Delete] do
    budget = count(budget, message)

    cond do
      budget.skipping? -> {[], budget}
      over_budget?(budget) -> {[{:forward, budget.begin}], %{budget | skipping?: true}}
      true -> {[{:forward, message}], budget}
    end
  end

  def admit(%__MODULE__{skipping?: true} = budget, %Commit{} = commit) do
    gap = %{
      xid: budget.begin.xid,
      lsn: commit.lsn,
      changes: budget.changes,
      bytes: budget.bytes,
      user_ids: Enum.sort(budget.user_ids)
    }

    {[{:gap, gap}], %{budget | skipping?: false}}
  end

  def admit(%__MODULE__{} = budget, message), do: {[{:forward, message}], budget}

  defp count(budget, message) do
    %{
      budget
      | changes: budget.changes + 1,
        bytes: budget.bytes + message_bytes(message),
        user_ids: put_owner(budget.user_ids, owner(budget, message))
    }
  end

  defp over_budget?(budget) do
    budget.changes > budget.max_changes or budget.bytes > budget.max_bytes
  end

  defp message_bytes(message) do
    message
    |> Map.take([:tuple_data, :old_tuple_data, :changed_key_tuple_data])
    |> Map.values()
    |> Enum.filter(&is_tuple/1)
    |> Enum.flat_map(&Tuple.to_list/1)
    |> Enum.sum_by(fn
      value when is_binary(value) -> byte_size(value)
      _value -> 0
    end)
  end

  defp owner(budget, message) do
    row =
      Map.get(message, :tuple_data) || Map.get(message, :old_tuple_data) ||
        Map.get(message, :changed_key_tuple_data)

    case Map.get(budget.owner_columns, message.relation_id) do
      column when is_integer(column) and is_tuple(row) -> elem(row, column)
      _no_owner -> nil
    end
  end

  defp put_owner(user_ids, user_id) when is_binary(user_id), do: MapSet.put(user_ids, user_id)
  defp put_owner(user_ids, _user_id), do: user_ids
end
