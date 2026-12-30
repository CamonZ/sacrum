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

  object :project do
    field :require_capabilities, non_null(:boolean)
    field :require_locations, non_null(:boolean)

    field :locations, non_null(list_of(non_null(:project_location))) do
      resolve(fn project, _, %{context: %{current_user: user}} ->
        {:ok, Accounts.ProjectLocations.list(user.id, project.id)}
      end)
    end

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
