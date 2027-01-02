defmodule Sacrum.Tasks.ExecutionPathTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Tasks.ExecutionPath

  # Nodes are small integers. `supported` lists the inference nodes that run.
  property "coverage agrees with walking every simple path" do
    check all(
            size <- integer(1..6),
            types <- list_of(member_of([:llm_inference, :execute, :finish]), length: size),
            edges <-
              list_of(tuple({integer(1..size), integer(1..(size + 1))}), max_length: size * 2),
            supported <- list_of(integer(1..size), max_length: size),
            max_runs: 400
          ) do
      types = types |> Enum.with_index(1) |> Map.new(fn {type, id} -> {id, type} end)
      edges = Enum.uniq(edges)

      path = %ExecutionPath{
        task_id: "task",
        start: 1,
        steps: Map.new(types, fn {id, type} -> {id, step(id, type)} end),
        next: Enum.group_by(edges, &elem(&1, 0), &elem(&1, 1))
      }

      {coverage, blocking} =
        ExecutionPath.assess(path, &if(&1.id not in supported, do: "missing"))

      walks = walks(1, [], types, edges, supported)
      blocked = for {:blocked, id} <- walks, uniq: true, do: id

      expected =
        cond do
          blocked == [] -> :all
          :end in walks -> :some
          true -> :none
        end

      assert coverage == expected
      assert blocking |> Enum.map(& &1.step_id) |> Enum.sort() == Enum.sort(blocked)
    end
  end

  # Node size + 1 is never defined, like the target of an undecodable route.
  defp walks(id, visited, types, edges, supported) do
    cond do
      types[id] in [nil, :finish] ->
        [:end]

      id in visited ->
        []

      types[id] == :llm_inference and id not in supported ->
        [{:blocked, id}]

      true ->
        case for {^id, to} <- edges, do: to do
          [] -> [:end]
          next -> Enum.flat_map(next, &walks(&1, [id | visited], types, edges, supported))
        end
    end
  end

  defp step(id, type) do
    profile =
      if type == :llm_inference,
        do: %{
          operation: "llm_inference",
          harness: "codex",
          provider: "openai",
          model: nil,
          configured?: false
        }

    %{
      id: id,
      name: nil,
      type: type,
      workflow_id: nil,
      workflow_name: nil,
      profile: profile,
      launched?: false
    }
  end
end
