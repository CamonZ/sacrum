defmodule SacrumWeb.Graphql.Types.PlacementPolicyTypes do
  @moduledoc "Declared repositories, owner placement policy and daemon evidence."
  use Absinthe.Schema.Notation
  import Absinthe.Resolution.Helpers, only: [batch: 3]
  alias Sacrum.Accounts.ProjectRepositories

  object :project_repository do
    @desc "Stable across renames and origin changes."
    field :id, non_null(:uuid4)
    field :project_id, non_null(:uuid4)
    field :name, non_null(:string)

    @desc "Canonical Git remote, `host[:port]/path`."
    field :origin, non_null(:string)

    @desc "What each of the account's locations last reported, including those that reported nothing."
    field :locations, non_null(list_of(non_null(:repository_location))) do
      resolve(fn repository, _, %{context: %{current_user: user}} ->
        batch({ProjectRepositories, :observations, user.id}, repository.id, fn results ->
          {:ok, Map.get(results, repository.id, [])}
        end)
      end)
    end
  end

  object :repository_location do
    field :location_id, non_null(:uuid4)
    field :discovery, non_null(:checkout_discovery)
    field :readiness, non_null(:checkout_readiness)
    field :revision, :string
    field :reported_at, :datetime
    field :expires_at, :datetime
  end

  enum :capability_kind do
    value(:os)
    value(:tool)
    value(:service)
    value(:provider)
    value(:harness)
  end

  @desc "What work needs from a machine. Never contains observations."
  object :placement_policy do
    field :version, non_null(:integer)

    @desc "Declared repositories that must all be checked out."
    field :repository_ids, non_null(list_of(non_null(:uuid4)))

    @desc "Every requirement must be met."
    field :requirements, non_null(list_of(non_null(:placement_requirement)))

    field :resources, non_null(list_of(non_null(:resource_quantity))) do
      resolve(fn policy, _, _ ->
        {:ok,
         for({name, amount} <- Enum.sort(policy.resources), do: %{name: name, amount: amount})}
      end)
    end
  end

  object :placement_requirement do
    @desc "Any one alternative meets the requirement."
    field :any_of, non_null(list_of(non_null(:placement_alternative)))
  end

  object :placement_alternative do
    field :kind, non_null(:capability_kind)
    field :name, non_null(:string)
    field :minimum_version, :string
    field :below_version, :string
  end

  object :resource_quantity do
    @desc "`cpu_cores`, `memory_mib`, `disk_mib` or `accelerator:<name>`."
    field :name, non_null(:string)
    field :amount, non_null(:integer)
  end

  input_object :placement_policy_input do
    @desc "Policy format. Only 1 is supported."
    field :version, non_null(:integer)
    field :repository_ids, non_null(list_of(non_null(:uuid4))), default_value: []

    field :requirements, non_null(list_of(non_null(:placement_requirement_input))),
      default_value: []

    field :resources, non_null(list_of(non_null(:resource_quantity_input))), default_value: []
  end

  input_object :placement_requirement_input do
    field :any_of, non_null(list_of(non_null(:placement_alternative_input)))
  end

  @desc "A version range is inclusive at the minimum and exclusive at the upper bound."
  input_object :placement_alternative_input do
    field :kind, non_null(:capability_kind)
    field :name, non_null(:string)
    field :minimum_version, :string
    field :below_version, :string
  end

  input_object :resource_quantity_input do
    field :name, non_null(:string)
    field :amount, non_null(:integer)
  end

  enum :evidence_status do
    value(:ready,
      description: "The probe confirmed that it works, not only that it is installed."
    )

    value(:unavailable, description: "The probe found it missing or not working.")
    value(:unknown, description: "The daemon could not decide.")
    value(:stale, description: "The evidence expired.")
  end

  object :capability_evidence do
    field :reported_at, non_null(:datetime)
    field :expires_at, non_null(:datetime)
    field :entries, non_null(list_of(non_null(:capability_evidence_entry)))
  end

  object :capability_evidence_entry do
    @desc "`TOOL` or `SERVICE`."
    field :kind, non_null(:capability_kind)
    field :name, non_null(:string)
    field :status, non_null(:evidence_status)
    field :version, :string

    @desc "Set when the observation holds only inside this project, such as a toolchain override."
    field :project_id, :uuid4
  end

  object :inference_evidence do
    field :reported_at, non_null(:datetime)
    field :expires_at, non_null(:datetime)
    field :entries, non_null(list_of(non_null(:inference_evidence_entry)))
  end

  object :inference_evidence_entry do
    field :provider, non_null(:string)
    field :harness, non_null(:string)
    field :status, non_null(:evidence_status)

    @desc "Inference step types the pair supports."
    field :operations, non_null(list_of(non_null(:string)))

    @desc "The only models it accepts. Null when the daemon states no restriction."
    field :models, list_of(non_null(:string))
  end

  @desc "A workflow step that a location cannot launch."
  object :blocking_step do
    @desc "The task that runs the step: the placed task or a child that shares its location."
    field :task_id, non_null(:uuid4)
    field :workflow_id, non_null(:uuid4)
    field :workflow_name, :string
    field :step_id, non_null(:uuid4)
    field :step_name, :string
    field :operation, non_null(:string)
    field :harness, :string
    field :provider, :string

    @desc "Null when the step leaves the model to the daemon."
    field :model, :string

    @desc """
    `missing`, `unavailable`, `unknown`, `stale`, `operation_unsupported` or
    `model_unsupported`.
    """
    field :problem, non_null(:string)
  end

  object :placement_policy_mutations do
    field :create_project_repository, :project_repository do
      arg(:project_id, non_null(:uuid4))
      arg(:name, non_null(:string))
      arg(:origin, non_null(:string))

      resolve(fn args, %{context: %{current_user: user}} ->
        ProjectRepositories.create(user.id, args.project_id, Map.take(args, [:name, :origin]))
      end)
    end

    @desc "A new origin discards what machines reported for the previous one."
    field :update_project_repository, :project_repository do
      arg(:id, non_null(:uuid4))
      arg(:name, :string)
      arg(:origin, :string)

      resolve(fn args, %{context: %{current_user: user}} ->
        ProjectRepositories.update(user.id, args.id, Map.take(args, [:name, :origin]))
      end)
    end

    @desc "Fails while the project policy or any ticket requires the repository."
    field :delete_project_repository, :project_repository do
      arg(:id, non_null(:uuid4))

      resolve(fn %{id: id}, %{context: %{current_user: user}} ->
        ProjectRepositories.delete(user.id, id)
      end)
    end

    @desc "Replaces the project's default policy. Null clears it."
    field :set_project_placement_policy, :project do
      arg(:project_id, non_null(:uuid4))
      arg(:policy, :placement_policy_input)

      resolve(fn args, %{context: %{current_user: user}} ->
        with {:ok, policy} <- required(args, :policy),
             do: ProjectRepositories.set_policy(user.id, args.project_id, policy)
      end)
    end

    @desc "Replaces what a ticket needs beyond its project's defaults. Null clears it."
    field :set_task_placement_additions, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:additions, :placement_policy_input)

      resolve(fn args, %{context: %{current_user: user}} ->
        with {:ok, additions} <- required(args, :additions),
             do: ProjectRepositories.set_additions(user.id, args.task_id, additions)
      end)
    end
  end

  # Clearing takes an explicit null, so a forgotten variable cannot erase a policy.
  defp required(args, name) do
    with :error <- Map.fetch(args, name), do: {:error, "#{name} is required, null clears it"}
  end
end
