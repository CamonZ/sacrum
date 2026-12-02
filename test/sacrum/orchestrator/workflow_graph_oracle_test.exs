defmodule Sacrum.Orchestrator.WorkflowGraphOracleTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts
  alias Sacrum.Orchestrator.WorkflowGraph
  alias Sacrum.OrchestratorFixtures, as: Fixtures
  alias Sacrum.Routing.SessionDirective

  property "each workflow sees exactly its own steps, directed edges and resolved sessions" do
    user = Fixtures.create_user()
    project = Fixtures.create_project(user)

    check all(left <- graph_spec(), right <- graph_spec(), max_runs: 30) do
      owner = Fixtures.create_workflow(user, project)
      neighbor = Fixtures.create_workflow(user, project)

      {:ok, _} =
        Accounts.WorkflowTransitions.insert(user.id, %{
          project_id: project.id,
          from_workflow_id: owner.id,
          to_workflow_id: neighbor.id
        })

      # Persist both graphs before loading either so neighboring rows exercise ownership.
      models =
        for {workflow, spec} <- [{owner, left}, {neighbor, right}] do
          {workflow, populate(user, workflow, spec)}
        end

      for {workflow, {ids, edges}} <- models do
        assert {:ok, graph} = WorkflowGraph.load(workflow)
        assert graph.workflow.id == workflow.id
        assert Enum.sort(Map.keys(graph.steps)) == Enum.sort(ids)
        assert Enum.sort(Enum.map(graph.workflow.workflow_steps, & &1.id)) == Enum.sort(ids)

        assert Enum.all?(graph.steps, fn {id, step} ->
                 step.id == id and step.workflow.id == workflow.id
               end)

        expected =
          Map.new(ids, fn id ->
            {id, Enum.sort(for {^id, to, _} <- edges, do: to)}
          end)

        assert Map.new(graph.transitions, fn {id, targets} -> {id, Enum.sort(targets)} end) ==
                 expected

        assert graph.transition_sessions ==
                 Map.new(
                   for {from, to, session} <- edges, session != nil, do: {{from, to}, session}
                 )
      end
    end
  end

  defp graph_spec do
    gen all(
          n <- integer(0..5),
          modes <- list_of(member_of([:absent, nil, :new, :fork, :resume]), length: n * n),
          explicit <- list_of(boolean(), length: n * n)
        ) do
      {n, Enum.zip(modes, explicit)}
    end
  end

  defp populate(user, workflow, {n, specs}) do
    ids = for order <- 1..n//1, do: Fixtures.create_step(user, workflow, %{step_order: order}).id
    pairs = for from <- ids, to <- ids, do: {from, to}

    edges =
      for {{from, to}, {mode, explicit}} <- Enum.zip(pairs, specs), from != to, mode != :absent do
        {authored, resolved} = directive(mode, explicit, from, to)

        {:ok, _} =
          Accounts.StepTransitions.insert(user.id, %{
            project_id: workflow.project_id,
            from_step_id: from,
            to_step_id: to,
            session: authored
          })

        {from, to, resolved}
      end

    {ids, edges}
  end

  defp directive(nil, _, _, _), do: {nil, nil}
  defp directive(:new, _, _, _), do: {%{"mode" => "new"}, %SessionDirective{mode: :new}}

  defp directive(mode, true, from, _),
    do:
      {%{"mode" => Atom.to_string(mode), "step_id" => from},
       %SessionDirective{mode: mode, step_id: from}}

  defp directive(mode, false, _, to),
    do: {%{"mode" => Atom.to_string(mode)}, %SessionDirective{mode: mode, step_id: to}}
end
