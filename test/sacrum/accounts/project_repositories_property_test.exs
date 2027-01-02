defmodule Sacrum.Accounts.ProjectRepositoriesPropertyTest do
  @moduledoc """
  Compares generated repository inventories, policies and version ranges with
  independent oracles. The inventory oracle keeps accepted snapshots and derives
  state from send order, while production folds each one on arrival.
  """
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts.{CheckoutInventories, ProjectRepositories, Projects}
  alias Sacrum.Capabilities
  alias Sacrum.Repo.{Daemons, Users}
  alias Sacrum.Repo.Schemas.PlacementPolicy

  @names ~w(api web worker)
  @sha String.duplicate("a", 40)

  setup do
    [owner, foreign] = for _ <- 1..2, do: create_user()
    %{owner: owner, repositories: declare(owner), foreign: foreign, theirs: declare(foreign)}
  end

  property "observations follow send order, and only complete snapshots prove absence", ctx do
    check all(
            commands <- list_of(command(), min_length: 3, max_length: 20),
            max_runs: 100
          ) do
      location = Ecto.UUID.generate()
      daemon = enroll(ctx.owner, location)
      {:ok, %{generation: generation}} = CheckoutInventories.open(daemon)

      snapshots =
        commands
        |> Enum.with_index(1)
        |> Enum.map(fn {{version, complete, entries, delay}, sequence} ->
          %{
            version: version,
            complete: complete,
            entries: entries,
            sequence: sequence,
            arrival: sequence + delay
          }
        end)

      # Each snapshot arrives twice, and delays let later ones overtake it.
      arrivals = snapshots |> Enum.sort_by(& &1.arrival) |> Enum.flat_map(&[&1, &1])

      accepted =
        Enum.reduce(arrivals, [], fn snapshot, accepted ->
          newest = accepted |> Enum.map(& &1.sequence) |> Enum.max(fn -> 0 end)
          result = CheckoutInventories.report(daemon, payload(snapshot, generation, ctx))

          if snapshot.sequence >= newest do
            assert {:ok, %{sequence: sequence}} = result
            assert sequence == snapshot.sequence
            Enum.uniq([snapshot | accepted])
          else
            assert result == {:error, :stale}
            accepted
          end
        end)

      assert observed(ctx.owner, ctx.repositories, location) == expected(accepted)
      assert observed(ctx.foreign, ctx.theirs, location) == Map.new(@names, &{&1, nil})
    end
  end

  test "a replay does not extend freshness", ctx do
    daemon = enroll(ctx.owner, Ecto.UUID.generate())
    {:ok, %{generation: generation}} = CheckoutInventories.open(daemon)
    snapshot = %{version: 2, complete: true, entries: %{"api" => true}, sequence: 1}
    report = fn -> CheckoutInventories.report(daemon, payload(snapshot, generation, ctx)) end

    assert {:ok, accepted} = report.()
    first = ProjectRepositories.observations(ctx.owner, [ctx.repositories["api"]])
    assert report.() == {:ok, accepted}
    assert ProjectRepositories.observations(ctx.owner, [ctx.repositories["api"]]) == first
  end

  property "the effective policy satisfies exactly what both parts ask for" do
    check all(defaults <- policy(), additions <- policy()) do
      merged = PlacementPolicy.merge(defaults, additions)

      for field <- [:repository_ids, :requirements] do
        actual = Map.fetch!(merged, field)
        both = Map.fetch!(defaults, field) ++ Map.fetch!(additions, field)
        assert MapSet.new(actual) == MapSet.new(both)
        assert actual == Enum.uniq(actual)
      end

      # A budget fits the merged amounts when it fits each part on its own.
      for cores <- 0..4, memory <- 0..4 do
        budget = %{"cpu_cores" => cores, "memory_mib" => memory}

        fits? = fn policy ->
          Enum.all?(policy.resources, fn {name, n} -> n <= budget[name] end)
        end

        assert fits?.(merged) == (fits?.(defaults) and fits?.(additions))
      end
    end
  end

  property "a resource name is judged the same in any spelling" do
    names =
      [{"cpu_cores", true}, {"accelerator:cuda", true}, {"gpu_hours", false}] ++
        for suffix <- ["/usr/bin/sh", "../x", "curl x | sh", "a:b", "", "ghp_#{@sha}"],
            do: {"accelerator:" <> suffix, false}

    check all(
            {name, valid?} <- member_of(names),
            upper <- list_of(boolean(), length: String.length(name)),
            [before, trailing] <- list_of(string([?\s, ?\t], max_length: 2), length: 2)
          ) do
      spelled =
        name
        |> String.graphemes()
        |> Enum.zip_with(upper, &if(&2, do: String.upcase(&1), else: &1))
        |> Enum.join()

      # Token formats are case-sensitive, so a credential keeps its own spelling.
      spelled =
        if name =~ "ghp_",
          do: String.upcase("accelerator") <> String.slice(name, 11..-1//1),
          else: spelled

      attrs = %{version: 1, resources: [%{name: before <> spelled <> trailing, amount: 1}]}

      if valid?,
        do: assert({:ok, %{resources: %{^name => 1}}} = PlacementPolicy.new(attrs)),
        else: assert({:error, %{errors: [resources: _]}} = PlacementPolicy.new(attrs))
    end
  end

  test "resources that are not a list are an error, not a crash" do
    assert {:error, %{errors: [resources: _]}} =
             PlacementPolicy.new(%{version: 1, resources: nil})
  end

  property "versions compare like fixed-width component numbers" do
    component = integer(0..12)
    version = list_of(component, min_length: 1, max_length: 4)

    check all(left <- version, right <- version) do
      number = fn parts ->
        (parts ++ [0, 0, 0]) |> Enum.take(4) |> Enum.reduce(0, &(&2 * 100 + &1))
      end

      {a, b} = {number.(left), number.(right)}
      expected = if a == b, do: :eq, else: if(a < b, do: :lt, else: :gt)

      assert Capabilities.compare_versions(Enum.join(left, "."), Enum.join(right, ".")) ==
               expected
    end
  end

  defp command do
    tuple({
      frequency([{1, constant(1)}, {5, constant(2)}]),
      boolean(),
      optional_map(Map.new(@names, &{&1, member_of([true, false, nil])})),
      integer(0..3)
    })
  end

  defp policy do
    gen all(
          ids <- list_of(member_of(policy_ids()), max_length: 3),
          tools <- list_of(member_of(~w(git forge mix)), max_length: 3),
          resources <- optional_map(Map.new(~w(cpu_cores memory_mib), &{&1, integer(1..4)}))
        ) do
      {:ok, policy} =
        PlacementPolicy.new(%{
          version: 1,
          repository_ids: ids,
          requirements: for(name <- tools, do: %{any_of: [%{kind: :tool, name: name}]}),
          resources: for({name, amount} <- resources, do: %{name: name, amount: amount})
        })

      %{policy | requirements: Enum.uniq(policy.requirements)}
    end
  end

  defp policy_ids, do: for(n <- 1..3, do: "0f4dbf4e-6a5e-4a53-9d0c-0a4f1c7f9a0#{n}")

  defp expected(accepted) do
    covering =
      accepted |> Enum.filter(&(&1.version == 2)) |> Enum.sort_by(& &1.sequence, :desc)

    {since, rest} = Enum.split_while(covering, &(not &1.complete))
    visible = since ++ Enum.take(rest, 1)

    Map.new(@names, fn name ->
      case Enum.find(visible, &is_map_key(&1.entries, name)) do
        nil -> {name, if(rest != [], do: :absent)}
        snapshot -> {name, {:present, snapshot.entries[name]}}
      end
    end)
  end

  defp observed(user, repositories, location) do
    rows = ProjectRepositories.observations(user, Map.values(repositories))

    Map.new(repositories, fn {name, id} ->
      row = rows |> Map.get(id, []) |> Enum.find(&(&1.location_id == location))

      {name,
       case row do
         nil -> nil
         %{discovery: :unknown} -> nil
         %{discovery: :absent} -> :absent
         %{readiness: :ready, revision: @sha} -> {:present, true}
         %{readiness: :not_ready} -> {:present, false}
         %{readiness: :unknown} -> {:present, nil}
       end}
    end)
  end

  defp payload(snapshot, generation, ctx) do
    base = %{
      "version" => snapshot.version,
      "generation" => generation,
      "sequence" => snapshot.sequence,
      "complete" => snapshot.complete,
      "checkouts" => []
    }

    entries =
      for {name, ready} <- snapshot.entries do
        %{
          "repository_id" => ctx.repositories[name],
          "origin" => "git@example.com:team/#{name}.git",
          "ready" => ready,
          "revision" => if(ready, do: @sha)
        }
      end

    if snapshot.version == 1,
      do: base,
      else: Map.merge(base, %{"ttl_seconds" => 300, "repositories" => entries})
  end

  defp declare(user) do
    {:ok, project} = Projects.insert(user, %{name: "Fleet"})

    Map.new(@names, fn name ->
      attrs = %{name: name, origin: "https://example.com/team/#{name}"}
      {:ok, repository} = ProjectRepositories.create(user, project.id, attrs)
      {name, repository.id}
    end)
  end

  defp enroll(user, location) do
    {:ok, daemon, token} = Daemons.create(user)
    {:ok, daemon, _} = Daemons.exchange_bootstrap(daemon.id, token, location_id: location)
    daemon
  end

  defp create_user do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Users.insert(%{
        email: "repositories-#{suffix}@example.com",
        username: "repositories#{suffix}",
        password: "password123"
      })

    user.id
  end
end
