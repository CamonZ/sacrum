defmodule Sacrum.Realtime.Cdc.TransactionBudgetTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Realtime.Cdc.TransactionBudget
  alias WalEx.Decoder.Messages.{Begin, Commit, Delete, Insert, Relation, Update}

  @owned_relation 1
  @unowned_relation 2

  @relations [
    %Relation{
      id: @owned_relation,
      namespace: "public",
      name: "owned",
      columns: [
        %Relation.Column{name: "id", type: "text"},
        %Relation.Column{name: "user_id", type: "text"},
        %Relation.Column{name: "body", type: "text"}
      ]
    },
    %Relation{
      id: @unowned_relation,
      namespace: "public",
      name: "unowned",
      columns: [
        %Relation.Column{name: "id", type: "text"},
        %Relation.Column{name: "body", type: "text"}
      ]
    }
  ]

  property "publisher sees each transaction whole within budget and a gap otherwise, never holding more than the budget" do
    check all(
            max_changes <- integer(1..6),
            max_bytes <- integer(1..80),
            transactions <- list_of(list_of(change_spec(), max_length: 9), max_length: 8),
            max_runs: 300
          ) do
      budget = TransactionBudget.new(max_changes: max_changes, max_bytes: max_bytes)

      messages =
        @relations ++ Enum.flat_map(Enum.with_index(transactions, 1), &transaction_messages/1)

      publisher =
        messages
        |> Enum.reduce({budget, publisher_model()}, fn message, {budget, publisher} ->
          {actions, budget} = TransactionBudget.admit(budget, message)
          publisher = Enum.reduce(actions, publisher, &apply_action/2)

          assert length(publisher.pending) <= max_changes
          assert Enum.sum_by(publisher.pending, &oracle_bytes/1) <= max_bytes

          {budget, publisher}
        end)
        |> elem(1)

      {expected_dispatched, expected_gaps} = oracle(transactions, max_changes, max_bytes)

      assert Enum.reverse(publisher.dispatched) == expected_dispatched
      assert Enum.reverse(publisher.gaps) == expected_gaps
    end
  end

  test "a transaction exactly at both limits is forwarded whole" do
    budget = TransactionBudget.new(max_changes: 2, max_bytes: 6)
    specs = List.duplicate({:insert, @unowned_relation, nil, nil, 2}, 2)

    {actions, _budget} = admit_all(budget, @relations ++ transaction_messages({specs, 1}))

    refute Enum.any?(actions, &match?({:gap, _}, &1))
    assert Enum.count(actions, &match?({:forward, %Insert{}}, &1)) == 2
  end

  test "the first change past either limit resets the publisher's transaction" do
    for {limits, specs} <- [
          {[max_changes: 1, max_bytes: 100],
           List.duplicate({:insert, @unowned_relation, nil, nil, 0}, 2)},
          {[max_changes: 10, max_bytes: 3], [{:insert, @unowned_relation, nil, nil, 3}]}
        ] do
      [begin | _rest] = messages = transaction_messages({specs, 7})

      {actions, _budget} = admit_all(TransactionBudget.new(limits), @relations ++ messages)

      forwarded =
        for {:forward, message} <- actions, not is_struct(message, Relation), do: message

      assert Enum.take(forwarded, -1) == [begin]
      refute Enum.any?(forwarded, &is_struct(&1, Commit))
      assert [{:gap, %{xid: 7, lsn: 7}}] = Enum.filter(actions, &match?({:gap, _}, &1))
    end
  end

  defp change_spec do
    one_of([
      tuple({constant(:insert), relation(), user(), constant(nil), integer(0..12)}),
      tuple(
        {constant(:update), relation(), user(), one_of([constant(nil), user()]), integer(0..12)}
      ),
      tuple({constant(:delete), relation(), user(), constant(nil), integer(0..12)}),
      tuple({constant(:delete_key), relation(), user(), constant(nil), integer(0..12)})
    ])
  end

  defp relation, do: member_of([@owned_relation, @unowned_relation])
  defp user, do: member_of(["u1", "u2", "u3"])

  defp transaction_messages({specs, xid}) do
    [%Begin{xid: xid, final_lsn: xid}] ++
      Enum.map(specs, &change_message/1) ++
      [%Commit{lsn: xid, end_lsn: xid}]
  end

  defp change_message({:insert, relation, user, _old_user, size}) do
    %Insert{relation_id: relation, tuple_data: row(relation, user, size)}
  end

  defp change_message({:update, relation, user, old_user, size}) do
    %Update{
      relation_id: relation,
      tuple_data: row(relation, user, size),
      old_tuple_data: old_user && row(relation, old_user, size)
    }
  end

  defp change_message({:delete, relation, user, _old_user, size}) do
    %Delete{relation_id: relation, old_tuple_data: row(relation, user, size)}
  end

  defp change_message({:delete_key, relation, _user, _old_user, _size}) do
    key = if relation == @owned_relation, do: {"k", nil, nil}, else: {"k", nil}
    %Delete{relation_id: relation, changed_key_tuple_data: key}
  end

  defp row(@owned_relation, user, size), do: {"k", user, body(size)}
  defp row(@unowned_relation, _user, size), do: {"k", body(size)}

  defp body(0), do: :unchanged_toast
  defp body(size), do: String.duplicate("x", size)

  defp oracle(transactions, max_changes, max_bytes) do
    transactions
    |> Enum.with_index(1)
    |> Enum.reduce({[], []}, fn {specs, xid}, {dispatched, gaps} ->
      changes = length(specs)
      bytes = specs |> Enum.map(&change_message/1) |> Enum.sum_by(&oracle_bytes/1)

      if changes <= max_changes and bytes <= max_bytes do
        {dispatched ++ [Enum.map(specs, &change_message/1)], gaps}
      else
        gap = %{
          xid: xid,
          lsn: xid,
          changes: changes,
          bytes: bytes,
          user_ids: specs |> Enum.flat_map(&oracle_owner/1) |> Enum.uniq() |> Enum.sort()
        }

        {dispatched, gaps ++ [gap]}
      end
    end)
  end

  defp oracle_bytes(%Delete{changed_key_tuple_data: {"k", _, _}}), do: 1
  defp oracle_bytes(%Delete{changed_key_tuple_data: {"k", _}}), do: 1

  defp oracle_bytes(change) do
    [Map.get(change, :tuple_data), Map.get(change, :old_tuple_data)]
    |> Enum.reject(&is_nil/1)
    |> Enum.sum_by(fn
      {"k", user, body} -> 1 + byte_size(user) + body_bytes(body)
      {"k", body} -> 1 + body_bytes(body)
    end)
  end

  defp body_bytes(:unchanged_toast), do: 0
  defp body_bytes(body), do: byte_size(body)

  defp oracle_owner({:delete_key, _relation, _user, _old_user, _size}), do: []
  defp oracle_owner({_kind, @owned_relation, user, _old_user, _size}), do: [user]
  defp oracle_owner(_spec), do: []

  defp publisher_model, do: %{pending: [], dispatched: [], gaps: []}

  defp apply_action({:forward, %Begin{}}, publisher), do: %{publisher | pending: []}
  defp apply_action({:forward, %Relation{}}, publisher), do: publisher

  defp apply_action({:forward, %Commit{}}, publisher) do
    %{publisher | dispatched: [Enum.reverse(publisher.pending) | publisher.dispatched]}
  end

  defp apply_action({:forward, change}, publisher) do
    %{publisher | pending: [change | publisher.pending]}
  end

  defp apply_action({:gap, gap}, publisher), do: %{publisher | gaps: [gap | publisher.gaps]}

  defp admit_all(budget, messages) do
    Enum.reduce(messages, {[], budget}, fn message, {actions, budget} ->
      {new_actions, budget} = TransactionBudget.admit(budget, message)
      {actions ++ new_actions, budget}
    end)
  end
end
