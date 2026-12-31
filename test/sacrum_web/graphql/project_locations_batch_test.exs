defmodule SacrumWeb.Graphql.ProjectLocationsBatchTest do
  @moduledoc """
  `Project.locations` returns the caller's memberships of each project, ordered by
  location, with one membership query for any number of projects.

  The oracle is built from the rows returned by each owner decision. It never reads
  memberships back. Both accounts bind the same location UUIDs.
  """
  use SacrumWeb.ConnCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts.{Daemons, ProjectLocations, Projects}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.Project
  alias SacrumWeb.Graphql.Schema

  @query "{ projects { id locations { locationId enabled generation } } }"
  @location_count 4

  setup do
    locations = for _ <- 1..@location_count, do: Ecto.UUID.generate()

    [owner, foreign] =
      for name <- ["owner", "foreign"] do
        unique = "#{name}#{System.unique_integer([:positive])}"
        user = create_user(%{email: "#{unique}@example.com", username: unique})
        Enum.each(locations, &enroll(user, &1))
        user
      end

    %{owner: owner, foreign: foreign, locations: locations}
  end

  property "batched listings equal the owner's decisions and individual reads", ctx do
    check all(
            owned <- list_of(decisions(), max_length: 6),
            foreign <- list_of(decisions(), min_length: 1, max_length: 3),
            max_runs: 60
          ) do
      Repo.delete_all(Project)
      expected = create_projects(ctx.owner, owned, ctx.locations)
      foreign_expected = create_projects(ctx.foreign, foreign, ctx.locations)

      {actual, statements} = capture_statements(fn -> list_projects(ctx.owner) end)

      assert actual == expected
      assert length(statements) == if(owned == [], do: 1, else: 2)
      assert list_projects(ctx.foreign) == foreign_expected

      for {project_id, rows} <- expected do
        assert ctx.owner.id |> ProjectLocations.list(project_id) |> Enum.map(&wire/1) == rows
      end
    end
  end

  test "the source excludes another account's project even when its record is loaded", ctx do
    [{owned_id, [row]}] =
      ctx.owner |> create_projects([[{0, true}]], ctx.locations) |> Map.to_list()

    [{foreign_id, [_]}] =
      ctx.foreign |> create_projects([[{0, true}]], ctx.locations) |> Map.to_list()

    projects = Enum.map([owned_id, foreign_id], &Repo.get!(Project, &1))

    %{loader: loader} = Schema.context(%{current_user: ctx.owner})

    [owned, foreign] =
      loader
      |> Dataloader.load_many(ProjectLocations, :locations, projects)
      |> Dataloader.run()
      |> Dataloader.get_many(ProjectLocations, :locations, projects)

    assert Enum.map(owned, &wire/1) == [row]
    assert foreign == []
  end

  test "an authenticated request lists only the caller's locations", ctx do
    expected =
      create_projects(ctx.owner, [[{0, true}, {1, false}], [{1, true}], []], ctx.locations)

    create_projects(ctx.foreign, [[{0, true}]], ctx.locations)

    response =
      ctx.conn
      |> authenticate(ctx.owner)
      |> post("/graphql", %{query: @query})
      |> json_response(200)

    refute response["errors"]
    assert by_project(response["data"]) == expected
  end

  # Repeated and conflicting decisions for one location are included.
  defp decisions,
    do: list_of(tuple({integer(0..(@location_count - 1)), boolean()}), max_length: 6)

  defp create_projects(user, projects, locations) do
    Map.new(projects, fn decisions ->
      name = "Project #{System.unique_integer([:positive])}"
      {:ok, project} = Projects.insert(user.id, %{name: name})

      latest =
        Map.new(decisions, fn {index, enabled} ->
          location_id = Enum.at(locations, index)
          {:ok, row} = ProjectLocations.set(user.id, project.id, location_id, enabled)
          {location_id, wire(row)}
        end)

      {project.id, latest |> Enum.sort() |> Enum.map(&elem(&1, 1))}
    end)
  end

  defp wire(row) do
    %{
      "locationId" => row.location_id,
      "enabled" => row.enabled,
      "generation" => row.generation
    }
  end

  defp list_projects(user) do
    assert {:ok, %{data: data} = result} =
             Absinthe.run(@query, Schema, context: %{current_user: user})

    refute result[:errors]
    by_project(data)
  end

  defp by_project(%{"projects" => projects}), do: Map.new(projects, &{&1["id"], &1["locations"]})

  # Dataloader queries from tasks that list this process as a caller.
  defp capture_statements(fun) do
    parent = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:sacrum, :repo, :query],
      fn _, _, %{query: statement}, _ ->
        if parent in [self() | Process.get(:"$callers", [])],
          do: send(parent, {handler, statement})
      end,
      nil
    )

    try do
      {fun.(), drain(handler)}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain(handler) do
    receive do
      {^handler, statement} -> [statement | drain(handler)]
    after
      0 -> []
    end
  end

  defp enroll(user, location_id) do
    {:ok, daemon, bootstrap} = Daemons.create(user.id)

    {:ok, _daemon, _pair} =
      Daemons.exchange_bootstrap(daemon.id, bootstrap, location_id: location_id)
  end
end
