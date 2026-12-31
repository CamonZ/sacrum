defmodule Sacrum.Accounts.CheckoutInventoryPropertyTest do
  @moduledoc """
  Compares generated inventory histories with the model in
  `formal/CheckoutInventory.tla`, extended with readiness.

  The oracle keeps every accepted snapshot and derives presence from send order.
  It never folds state on arrival, which is what production does. A second
  account binds the same location UUID and must stay unchanged.
  """
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts.{CheckoutInventories, ProjectLocations, Projects}
  alias Sacrum.Repo.{Daemons, Users}
  alias Sacrum.Repo.ProjectLocations, as: ProjectLocationsRepo
  alias Sacrum.Repo.Schemas.Daemon

  @projects [:matched, :associated, :other]

  setup do
    [owner, foreign] = for _ <- 1..2, do: create_user()

    projects =
      Map.new(@projects, fn name ->
        {:ok, project} = Projects.insert(owner, %{name: "#{name}"})

        {:ok, project} =
          Projects.update(project, %{
            require_locations: true,
            origin: if(name != :associated, do: "https://example.com/team/#{name}.git")
          })

        {name, project.id}
      end)

    {:ok, foreign_project} =
      Projects.insert(foreign, %{name: "Foreign", origin: "https://example.com/team/matched"})

    %{owner: owner, foreign: foreign, projects: projects, foreign_project: foreign_project.id}
  end

  property "availability follows send order, owner policy and fresh readiness", ctx do
    check all(commands <- list_of(command(), min_length: 5, max_length: 25), max_runs: 150) do
      location = Ecto.UUID.generate()
      daemon = enroll(ctx.owner, location)
      foreign_state = seed_foreign(ctx, location)

      state = %{
        daemon: daemon,
        generations: [open(daemon)],
        sent: [],
        accepted: [],
        policy: %{},
        ready: %{},
        report_sequence: 1
      }

      Enum.reduce([{:send, true, [:matched]}, {:deliver, 0} | commands], state, fn command,
                                                                                   state ->
        state = step(command, state, ctx)
        assert_state(state, ctx)
        state
      end)

      assert ProjectLocations.availability(ctx.foreign, [ctx.foreign_project])
             |> Map.fetch!(ctx.foreign_project)
             |> Enum.find(&(&1.location_id == location)) == foreign_state
    end
  end

  defp command do
    frequency([
      {1, constant(:connect)},
      {5, tuple({constant(:send), boolean(), list_of(member_of(@projects), max_length: 4)})},
      {8, tuple({constant(:deliver), integer(0..5)})},
      {3, tuple({constant(:policy), member_of(@projects), boolean()})},
      {4, tuple({constant(:ready), member_of(@projects), boolean()})},
      {1, constant(:foreign_id)}
    ])
  end

  defp step(:connect, state, _ctx),
    do: %{state | generations: [open(state.daemon) | state.generations]}

  defp step({:send, complete, items}, state, ctx) do
    [generation | _] = state.generations
    index = length(state.sent) + 1

    payload = %{
      "version" => 1,
      "generation" => generation,
      "sequence" => index,
      "complete" => complete,
      "checkouts" => Enum.map(items, &checkout(&1, ctx))
    }

    snapshot = %{index: index, complete: complete, items: items, payload: payload}
    %{state | sent: [snapshot | state.sent]}
  end

  # Newest first, so replays and reordered neighbours are common.
  defp step({:deliver, offset}, %{sent: sent} = state, _ctx) when offset >= length(sent),
    do: state

  defp step({:deliver, offset}, state, ctx) do
    snapshot = Enum.at(state.sent, offset)
    [generation | _] = state.generations
    newest = state.accepted |> Enum.map(& &1.index) |> Enum.max(fn -> 0 end)
    result = CheckoutInventories.report(state.daemon, snapshot.payload)

    if snapshot.payload["generation"] == generation and snapshot.index >= newest do
      state = %{state | accepted: Enum.uniq([snapshot | state.accepted])}
      ids = state |> present() |> Enum.map(&ctx.projects[&1]) |> Enum.sort()
      assert result == {:ok, %{sequence: snapshot.index, project_ids: ids}}
      state
    else
      assert result == {:error, :stale}
      state
    end
  end

  defp step({:policy, project, enabled}, state, ctx) do
    assert {:ok, _} =
             ProjectLocations.set(
               ctx.owner,
               ctx.projects[project],
               state.daemon.location_id,
               enabled
             )

    if state.policy[project] == enabled,
      do: state,
      else: %{
        state
        | policy: Map.put(state.policy, project, enabled),
          ready: Map.delete(state.ready, project)
      }
  end

  defp step({:ready, project, ready}, state, ctx) do
    id = ctx.projects[project]
    desired = Enum.find(ProjectLocations.desired(state.daemon), &(&1.project_id == id))
    assert is_nil(desired) == (state.policy[project] != true)

    if desired do
      report = %{
        "project_id" => id,
        "generation" => desired.generation,
        "sequence" => state.report_sequence,
        "ready" => ready,
        "revision" => if(ready, do: String.duplicate("a", 40))
      }

      assert {:ok, _} = ProjectLocations.report(state.daemon, report)

      %{
        state
        | ready: Map.put(state.ready, project, ready),
          report_sequence: state.report_sequence + 1
      }
    else
      state
    end
  end

  defp step(:foreign_id, state, ctx) do
    [generation | _] = state.generations

    payload = %{
      "version" => 1,
      "generation" => generation,
      "sequence" => length(state.sent) + 1,
      "complete" => true,
      "checkouts" => [%{"project_id" => ctx.foreign_project}]
    }

    assert CheckoutInventories.report(state.daemon, payload) ==
             {:error, {:unknown_projects, [ctx.foreign_project]}}

    state
  end

  defp present(state) do
    state.accepted
    |> Enum.sort_by(& &1.index, :desc)
    |> Enum.reduce_while([], fn
      %{complete: true, items: items}, acc -> {:halt, items ++ acc}
      %{items: items}, acc -> {:cont, items ++ acc}
    end)
    |> Enum.uniq()
  end

  defp assert_state(state, ctx) do
    ids = Map.values(ctx.projects)
    actual = ProjectLocations.availability(ctx.owner, ids)
    present = present(state)
    completed? = Enum.any?(state.accepted, & &1.complete)

    for {name, id} <- ctx.projects do
      row =
        actual |> Map.get(id, []) |> Enum.find(&(&1.location_id == state.daemon.location_id))

      discovery =
        cond do
          name in present -> :present
          completed? -> :absent
          true -> :unknown
        end

      available =
        state.policy[name] == true and state.ready[name] == true and discovery != :absent

      if discovery != :present and is_nil(state.policy[name]) do
        assert is_nil(row)
      else
        assert row.discovery == discovery

        assert row.policy ==
                 %{nil => :undecided, true => :allowed, false => :denied}[state.policy[name]]

        assert row.readiness ==
                 %{nil => :unknown, true => :ready, false => :not_ready}[state.ready[name]]

        assert row.available == available
      end

      query = from d in Daemon, where: d.id == ^state.daemon.id
      assert Repo.exists?(ProjectLocationsRepo.candidates(query, id)) == available
    end
  end

  defp checkout(:associated, ctx), do: %{"project_id" => ctx.projects.associated}
  defp checkout(name, _ctx), do: %{"origin" => "git@example.com:team/#{name}.git"}

  defp seed_foreign(ctx, location) do
    daemon = enroll(ctx.foreign, location)

    payload = %{
      "version" => 1,
      "generation" => open(daemon),
      "sequence" => 1,
      "complete" => true,
      "checkouts" => [%{"origin" => "https://example.com/team/matched"}]
    }

    assert {:ok, %{project_ids: [id]}} = CheckoutInventories.report(daemon, payload)
    assert id == ctx.foreign_project

    ctx.foreign
    |> ProjectLocations.availability([id])
    |> Map.fetch!(id)
    |> Enum.find(&(&1.location_id == location))
  end

  defp open(daemon) do
    assert {:ok, %{generation: generation, sequence: 0}} = CheckoutInventories.open(daemon)
    generation
  end

  defp enroll(user_id, location) do
    {:ok, daemon, token} = Daemons.create(user_id)
    {:ok, daemon, _} = Daemons.exchange_bootstrap(daemon.id, token, location_id: location)
    daemon
  end

  defp create_user do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Users.insert(%{
        email: "inventory-#{suffix}@example.com",
        username: "inventory#{suffix}",
        password: "password123"
      })

    user.id
  end
end
