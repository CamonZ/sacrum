defmodule SacrumWeb.Graphql.Types.ProjectType do
  @moduledoc """
  GraphQL type definition for Project resource.
  """

  use Absinthe.Schema.Notation
  import Absinthe.Resolution.Helpers

  alias Sacrum.Accounts
  alias Sacrum.Repo.Schemas.Project

  object :project_location do
    field :location_id, non_null(:uuid4)
    field :enabled, non_null(:boolean)
    field :generation, non_null(:uuid4)
    field :ready, :boolean
    field :revision, :string
    field :sequence, :integer
    field :reported_at, :datetime
  end

  enum :checkout_discovery do
    value(:unknown, description: "No current complete inventory covers this location.")
    value(:present, description: "An accepted inventory listed it.")
    value(:absent, description: "A complete inventory omitted it.")
  end

  enum :checkout_policy do
    value(:undecided, description: "The owner has not set a policy. Execution is not allowed.")
    value(:allowed)
    value(:denied)
  end

  enum :checkout_readiness do
    value(:unknown, description: "Nothing was reported, or the daemon could not decide.")
    value(:stale, description: "The last report expired, five minutes after receipt at most.")
    value(:not_ready)
    value(:ready)
  end

  object :project_availability do
    field :location_id, non_null(:uuid4)
    field :discovery, non_null(:checkout_discovery)
    field :policy, non_null(:checkout_policy)
    field :readiness, non_null(:checkout_readiness)

    @desc """
    Allowed, freshly ready and not absent. Daemon connection, capacity and
    capabilities are checked separately at admission.
    """
    field :available, non_null(:boolean)

    @desc "When an accepted inventory last listed the project. Null unless present."
    field :discovered_at, :datetime
  end

  object :project do
    field :require_capabilities, non_null(:boolean)
    field :require_locations, non_null(:boolean)

    field :locations, non_null(list_of(non_null(:project_location))) do
      resolve(dataloader(Accounts.ProjectLocations))
    end

    @desc "Every location with a discovered checkout or an owner policy for this project."
    field :availability, non_null(list_of(non_null(:project_availability))) do
      resolve(fn project, _, %{context: %{current_user: user}} ->
        batch({Accounts.ProjectLocations, :availability, user.id}, project.id, fn results ->
          {:ok, Map.get(results, project.id, [])}
        end)
      end)
    end

    @desc "Repositories the owner declared, ordered by name."
    field :repositories, non_null(list_of(non_null(:project_repository))) do
      resolve(fn project, _, %{context: %{current_user: user}} ->
        batch({Accounts.ProjectRepositories, :by_project, user.id}, project.id, fn results ->
          {:ok, Map.get(results, project.id, [])}
        end)
      end)
    end

    @desc """
    Published commits that unfinished dependents in any project need. Daemons look for these in the
    project's checkouts and report the ones they can read.
    """
    field :required_revisions, non_null(list_of(non_null(:string))) do
      resolve(fn project, _, %{context: %{current_user: user}} ->
        batch({Accounts.DependencyInputs, :required_revisions, user.id}, project.id, fn results ->
          {:ok, Map.get(results, project.id, [])}
        end)
      end)
    end

    @desc "Default needs of every ticket. Enforced while `requireCapabilities` is true."
    field :placement_policy, :placement_policy

    @desc "Canonical Git remote (`host[:port]/path`) that checkout inventories match."
    field :origin, :string

    field :id, :id
    field :name, :string
    field :slug, :string

    @desc """
    Prefix of task keys such as `VTB-1`. Null until set; setting it numbers the
    project's existing tasks and enables numbering. Immutable once tasks are numbered.
    """
    field :key_prefix, :string

    @desc "True once a task number has been issued, even if all numbered tasks were deleted."
    field :key_prefix_locked, non_null(:boolean) do
      resolve(fn project, _args, _resolution -> {:ok, Project.key_prefix_locked?(project)} end)
    end

    field :description, :string
    field :inserted_at, :datetime
    field :updated_at, :datetime

    # Associations
    field :workflows, list_of(:workflow) do
      resolve(dataloader(Sacrum.Accounts.Workflows))
    end

    field :artifacts, list_of(:artifact) do
      resolve(fn project, _args, %{context: %{current_user: user}} ->
        artifacts =
          Accounts.Artifacts.list_for_subject(user.id, project.id, "project", project.id)

        {:ok, artifacts}
      end)
    end
  end

  object :project_queries do
    field :projects, list_of(:project) do
      resolve(fn _args, %{context: %{current_user: user}} ->
        projects = Accounts.Projects.list_by(user.id)
        {:ok, projects}
      end)
    end

    field :project, :project do
      arg(:id, non_null(:uuid4))

      resolve(fn %{id: id}, %{context: %{current_user: user}} ->
        case Accounts.Projects.get_by(user.id, conditions: [id: id]) do
          {:ok, project} -> {:ok, project}
          error -> error
        end
      end)
    end
  end

  object :project_mutations do
    field :set_project_location, :project_location do
      arg(:project_id, non_null(:uuid4))
      arg(:location_id, non_null(:uuid4))
      arg(:enabled, non_null(:boolean))

      resolve(fn args, %{context: %{current_user: user}} ->
        Accounts.ProjectLocations.set(user.id, args.project_id, args.location_id, args.enabled)
      end)
    end

    field :create_project, :project do
      arg(:name, non_null(:string))
      arg(:description, :string)
      arg(:slug, :string)
      arg(:origin, :string)
      arg(:key_prefix, :string)

      arg(:codex_installed, non_null(:boolean),
        description: "Whether the GUI has Codex installed."
      )

      arg(:claude_installed, non_null(:boolean),
        description: "Whether the GUI has Claude installed."
      )

      resolve(fn args, %{context: %{current_user: user}} ->
        Accounts.Projects.insert(user.id, args)
      end)
    end

    field :update_project, :project do
      arg(:require_capabilities, :boolean)
      arg(:require_locations, :boolean)
      arg(:id, non_null(:uuid4))
      arg(:name, :string)
      arg(:description, :string)
      arg(:slug, :string)
      arg(:origin, :string)
      arg(:key_prefix, :string)

      resolve(fn %{id: id} = args, %{context: %{current_user: user}} ->
        with {:ok, project} <- Accounts.Projects.get_by(user.id, conditions: [id: id]) do
          attrs = Map.drop(args, [:id])
          Accounts.Projects.update(project, attrs)
        end
      end)
    end

    field :delete_project, :project do
      arg(:id, non_null(:uuid4))

      resolve(fn %{id: id}, %{context: %{current_user: user}} ->
        with {:ok, project} <- Accounts.Projects.get_by(user.id, conditions: [id: id]) do
          Accounts.Projects.delete(project)
        end
      end)
    end
  end
end
