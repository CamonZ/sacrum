defmodule Sacrum.Orchestrator.Routing.WaitChildren.SnapshotTest do
  use ExUnit.Case, async: true

  alias Sacrum.Orchestrator.Routing.WaitChildren.Snapshot
  alias Sacrum.Repo.Schemas.Task

  test "all intersections of completion, dependency and parking have one counted state" do
    parent = %Task{id: Ecto.UUID.generate()}

    for {done, blocked, parked, state} <- [
          {false, false, false, "in_flight"},
          {false, false, true, "parked"},
          {false, true, false, "blocked"},
          {false, true, true, "blocked"},
          {true, false, false, "done"},
          {true, false, true, "parked"},
          {true, true, false, "done"},
          {true, true, true, "blocked"}
        ] do
      child = %Task{
        id: Ecto.UUID.generate(),
        parent_id: parent.id,
        completed_at: if(done, do: DateTime.utc_now())
      }

      snapshot =
        Snapshot.build(parent, %{
          direct_children: [child],
          descendants: [child],
          blocked_ids: MapSet.new(if(blocked, do: [child.id], else: [])),
          parked_ids: MapSet.new(if(parked, do: [child.id], else: []))
        })

      assert [%{"state" => ^state}] = snapshot["direct_children"]
      assert snapshot["descendants"] == snapshot["direct_children"]

      for bucket <- ~w(blocked parked in_flight done), prefix <- ~w(direct descendants) do
        assert snapshot["counts"]["#{prefix}_#{bucket}"] == if(bucket == state, do: 1, else: 0)
      end
    end
  end
end
