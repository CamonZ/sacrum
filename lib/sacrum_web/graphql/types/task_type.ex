defmodule SacrumWeb.Graphql.Types.TaskType do
  @moduledoc """
  GraphQL type definition for Task resource.
  """

  use Absinthe.Schema.Notation
  import Absinthe.Resolution.Helpers

  require Logger

  alias Sacrum.Accounts
  alias Sacrum.Accounts.DependencyInputs
  alias Sacrum.Orchestrator.TaskRegistry
  alias Sacrum.Repo.Schemas.PlacementPolicy
  alias Sacrum.Repo.Schemas.Project
  alias Sacrum.Repo.Schemas.Task
  alias Sacrum.Repo.TaskDependencies
  alias Sacrum.Repo.TaskWorkflows
  alias Sacrum.TaskRuns.RunControls
  alias SacrumWeb.Graphql.ShortIdErrors

  object :task_run_controls do
    field :runnable, non_null(:boolean)
    field :stoppable, non_null(:boolean)
    field :disabled_reason_code, :string
    field :disabled_reason, :string
    field :active_run, :task_run
  end

  object :task_workspace do
    field :daemon_id, :uuid4
    field :worktree_path, :string
  end

  object :task do
    field :id, :id

    @desc """
    Project-scoped task number; shared by all task levels and never reused. Null
    until the project has a key prefix.
    """
    field :number, :integer

    @desc """
    Human-readable key such as `VTB-1`, unique within the task's project. Null
    until the project has a key prefix.
    """
    field :key, :string do
      resolve(
        dataloader(Accounts.Projects, :project,
          callback: fn project, task, _args -> {:ok, task_key(project, task)} end
        )
      )
    end

    field :title, :string
    field :description, :string
    field :level, :string
    field :priority, :string
    field :tags, list_of(:string)
    field :rejection_reason, :string
    field :started_at, :datetime
    field :completed_at, :datetime

    field :pinned_location_id, :uuid4
    field :placement_requirements, list_of(non_null(:string))

    @desc "What this ticket needs beyond its project's defaults."
    field :placement_additions, :placement_policy

    @desc "Project defaults combined with this ticket's additions. Null when neither is set."
    field :effective_placement_policy, :placement_policy do
      resolve(
        dataloader(Accounts.Projects, :project,
          callback: fn project, task, _args ->
            {:ok, PlacementPolicy.merge(project.placement_policy, task.placement_additions)}
          end
        )
      )
    end

    @desc "Commits that other machines can obtain this task's work from. A new run clears them."
    field :published_revisions, non_null(list_of(non_null(:string)))

    @desc "What this task needs from each of its direct blockers."
    field :dependency_inputs, non_null(list_of(non_null(:task_dependency_input))) do
      resolve(fn task, _, %{context: %{current_user: user}} ->
        batch({DependencyInputs, :by_task, user.id}, task.id, fn results ->
          {:ok, Map.get(results, task.id, [])}
        end)
      end)
    end

    field :workspace, :task_workspace do
      resolve(fn task, _args, _resolution ->
        {:ok, Task.workspace_payload(task)}
      end)
    end

    field :worktree, :string do
      resolve(fn task, _args, _resolution -> {:ok, Task.legacy_worktree(task)} end)
    end

    field :archived, :boolean
    field :inserted_at, :datetime
    field :updated_at, :datetime

    @desc """
    Compatibility task queue status. New derivations write `ready` or `done`;
    use `activeRun`, `taskRuns`, or `runControls.activeRun.status` for automation lifecycle.
    """
    field :status, :string

    # Associations
    field :project_id, :id

    field :project, :project do
      resolve(dataloader(Accounts.Projects))
    end

    field :workflow_id, :id

    field :workflow, :workflow do
      resolve(dataloader(Accounts.Workflows))
    end

    field :current_step_id, :id

    field :current_step, :workflow_step do
      resolve(dataloader(Accounts.WorkflowSteps))
    end

    field :parent_id, :id

    field :parent, :task do
      resolve(dataloader(Accounts.Tasks))
    end

    field :children, list_of(:task) do
      resolve(dataloader(Accounts.Tasks))
    end

    field :sections, list_of(:task_section) do
      resolve(dataloader(Accounts.Sections))
    end

    field :code_refs, list_of(:code_ref) do
      resolve(dataloader(Accounts.CodeRefs))
    end

    field :blockers, list_of(:task) do
      resolve(dataloader(Accounts.Tasks))
    end

    field :dependents, list_of(:task) do
      resolve(dataloader(Accounts.Tasks))
    end

    field :task_runs, list_of(:task_run) do
      resolve(dataloader(Accounts.TaskRuns))
    end

    field :artifacts, list_of(:artifact) do
      resolve(&resolve_task_artifacts/3)
    end

    field :run_controls, :task_run_controls do
      resolve(fn task, _args, %{context: %{current_user: user}} ->
        batch({RunControls, :for_tasks, user.id}, task, fn results ->
          {:ok, Map.fetch!(results, task.id)}
        end)
      end)
    end
  end

  object :task_queries do
    field :tasks, list_of(:task) do
      arg(:project_id, non_null(:uuid4))
      arg(:level, :string)
      arg(:priority, :string)
      arg(:parent_id, :uuid4)

      @desc """
      Compatibility filter over persisted Task.status. Prefer TaskRun fields for
      active run lifecycle and workflow/currentStep for workflow position.
      """
      arg(:status, :string)
      arg(:step_id, :uuid4)
      arg(:tags, list_of(:string))
      arg(:search, :string)
      arg(:workflow_id, :uuid4)
      arg(:root_only, :boolean)
      arg(:blocked, :boolean)
      arg(:include_archived, :boolean, default_value: false)

      resolve(fn args, %{context: %{current_user: user}} ->
        project_id = Map.get(args, :project_id)
        include_archived = Map.get(args, :include_archived, false)

        conditions =
          Enum.reject(
            [
              project_id: project_id,
              level: Map.get(args, :level),
              priority: Map.get(args, :priority),
              parent_id: Map.get(args, :parent_id),
              status: Map.get(args, :status),
              step_id: Map.get(args, :step_id),
              tags: Map.get(args, :tags),
              search: Map.get(args, :search),
              workflow_id: Map.get(args, :workflow_id),
              root_only: Map.get(args, :root_only),
              blocked: Map.get(args, :blocked),
              archived: if(include_archived, do: nil, else: false)
            ],
            fn {_k, v} -> is_nil(v) end
          )

        tasks = Accounts.Tasks.list_tasks(user.id, conditions: conditions)
        {:ok, tasks}
      end)
    end

    field :task, :task do
      arg(:id, non_null(:uuid4))

      resolve(fn %{id: id}, %{context: %{current_user: user}} ->
        case Accounts.Tasks.find(user.id, id) do
          {:ok, task} -> {:ok, task}
          error -> error
        end
      end)
    end

    @desc "Candidate locations for a task in admission order. Reserves nothing."
    field :placement_decisions, non_null(list_of(non_null(:placement_decision))) do
      arg(:task_id, non_null(:uuid4))

      resolve(fn %{task_id: id}, %{context: %{current_user: user}} ->
        Accounts.Tasks.placement_decisions(user.id, id)
      end)
    end

    field :list_ready, list_of(:task) do
      arg(:project_id, non_null(:uuid4))

      resolve(fn %{project_id: project_id}, %{context: %{current_user: user}} ->
        tasks = Accounts.Tasks.ready(user.id, project_id)
        {:ok, tasks}
      end)
    end

    field :resolve_short_id, :task do
      arg(:project_id, non_null(:uuid4))
      arg(:prefix, non_null(:string))

      resolve(fn %{project_id: project_id, prefix: prefix}, %{context: %{current_user: user}} ->
        user.id
        |> Accounts.Tasks.resolve_short_id(project_id, prefix)
        |> ShortIdErrors.format("task", prefix)
      end)
    end

    @desc "Resolves a task by its readable key (`VTB-12`) within a project."
    field :task_by_key, :task do
      arg(:project_id, non_null(:uuid4))
      arg(:key, non_null(:string))

      resolve(fn %{project_id: project_id, key: key}, %{context: %{current_user: user}} ->
        case Accounts.Tasks.find_by_key(user.id, project_id, key) do
          {:ok, task} ->
            {:ok, task}

          {:error, :not_found} ->
            {:error, "task with key '#{key}' not found"}

          {:error, :invalid_key} ->
            {:error, "invalid task key '#{key}': expected PREFIX-NUMBER such as VTB-1"}
        end
      end)
    end

    field :find_path, list_of(:id) do
      arg(:from_id, non_null(:uuid4))
      arg(:to_id, non_null(:uuid4))

      resolve(fn %{from_id: from_id, to_id: to_id}, %{context: %{current_user: user}} ->
        with {:ok, from_task} <- Accounts.Tasks.find(user.id, from_id),
             {:ok, to_task} <- Accounts.Tasks.find(user.id, to_id) do
          TaskDependencies.find_path(from_task, to_task)
        end
      end)
    end
  end

  enum :dependency_input do
    value(:source,
      description: "The blocker's commits, or the machine that holds its unpublished work."
    )

    value(:control, description: "Nothing. The dependency only orders the work.")
    value(:artifact, description: "A named artifact attached to the blocker.")
  end

  object :task_dependency_input do
    field :depends_on_id, non_null(:uuid4)

    @desc "Project of the blocker. It can differ from the dependent's project."
    field :depends_on_project_id, non_null(:uuid4)
    field :input, non_null(:dependency_input)

    @desc "Logical name of the artifact. Null for other inputs."
    field :artifact_name, :string
  end

  object :placement_decision do
    field :daemon_id, non_null(:uuid4), resolve: fn row, _, _ -> {:ok, row.daemon.id} end
    field :location_id, :uuid4, resolve: fn row, _, _ -> {:ok, row.daemon.location_id} end

    @desc "Null when the location can take the work now, otherwise an admission reason code."
    field :reason, :string

    @desc "Requirements or resource names behind the reason, when it concerns specific ones."
    field :unmet, non_null(list_of(non_null(:string)))

    @desc "Steps behind `missing_execution_profile`. Empty for every other reason."
    field :blocking_steps, non_null(list_of(non_null(:blocking_step)))
  end

  object :task_mutations do
    field :create_task, :task do
      arg(:project_id, non_null(:uuid4))
      arg(:title, non_null(:string))
      arg(:description, :string)
      arg(:level, :string)
      arg(:priority, :string)
      arg(:tags, list_of(:string))
      arg(:pinned_location_id, :uuid4)
      arg(:placement_requirements, list_of(non_null(:string)))
      arg(:worktree, :string)
      arg(:parent_id, :uuid4)
      arg(:workflow_id, :uuid4)
      arg(:sections, list_of(:task_section_create_input))

      resolve(fn args, %{context: %{current_user: user}} ->
        project_id = Map.get(args, :project_id)

        attrs = Map.drop(args, [:project_id])
        Accounts.Tasks.insert(user.id, project_id, attrs)
      end)
    end

    field :update_task, :task do
      arg(:id, non_null(:uuid4))
      arg(:title, :string)
      arg(:description, :string)
      arg(:level, :string)
      arg(:priority, :string)
      arg(:tags, list_of(:string))
      arg(:rejection_reason, :string)
      arg(:started_at, :datetime)
      arg(:completed_at, :datetime)
      arg(:pinned_location_id, :uuid4)
      arg(:placement_requirements, list_of(non_null(:string)))
      arg(:worktree, :string)
      arg(:clear_workspace, :boolean)
      arg(:archived, :boolean)
      arg(:parent_id, :uuid4)
      arg(:depends_on_ids, list_of(:uuid4))
      arg(:sections, list_of(:task_section_input))
      arg(:section_deletions, list_of(:uuid4))

      resolve(fn %{id: id} = args, %{context: %{current_user: user}} ->
        with {:ok, task} <- Accounts.Tasks.find(user.id, id) do
          attrs = Map.drop(args, [:id])
          Accounts.Tasks.update(task, attrs)
        end
      end)
    end

    field :delete_task, :task do
      arg(:id, non_null(:uuid4))
      arg(:cascade, :boolean, default_value: true)

      resolve(fn %{id: id, cascade: cascade}, %{context: %{current_user: user}} ->
        with {:ok, task} <- Accounts.Tasks.find(user.id, id) do
          Accounts.Tasks.delete(task, cascade: cascade)
        end
      end)
    end

    @desc "Blocks a task until another one completes, also one in another project of the account."
    field :create_task_dependency, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:depends_on_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id, depends_on_id: dep_id}, %{context: %{current_user: user}} ->
        with {:ok, task} <- Accounts.Tasks.find(user.id, task_id),
             {:ok, dep_task} <- Accounts.Tasks.find(user.id, dep_id) do
          TaskDependencies.add_dependency(task, dep_task)
        end
      end)
    end

    field :delete_task_dependency, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:depends_on_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id, depends_on_id: dep_id}, %{context: %{current_user: user}} ->
        with {:ok, task} <- Accounts.Tasks.find(user.id, task_id),
             {:ok, dep_task} <- Accounts.Tasks.find(user.id, dep_id) do
          TaskDependencies.remove_dependency(task, dep_task)
        end
      end)
    end

    @desc """
    Changes what an existing dependency needs. New dependencies need the source within
    a project and nothing (`CONTROL`) across projects.
    """
    field :set_task_dependency_input, :task_dependency_input do
      arg(:task_id, non_null(:uuid4))
      arg(:depends_on_id, non_null(:uuid4))
      arg(:input, non_null(:dependency_input))
      arg(:artifact_name, :string)

      resolve(fn args, %{context: %{current_user: user}} ->
        attrs = Map.take(args, [:input, :artifact_name])
        DependencyInputs.put_input(user.id, args.task_id, args.depends_on_id, attrs)
      end)
    end

    @desc """
    Replaces the commits that contain the task's work and can be fetched from its
    repositories. An empty list withdraws them. Nothing is pushed.
    """
    field :set_task_published_revisions, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:revisions, non_null(list_of(non_null(:string))))

      resolve(fn args, %{context: %{current_user: user}} ->
        DependencyInputs.publish(user.id, args.task_id, args.revisions)
      end)
    end

    field :sync_task_dependencies, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:depends_on_ids, non_null(list_of(:uuid4)))

      resolve(fn %{task_id: task_id, depends_on_ids: depends_on_ids},
                 %{context: %{current_user: user}} ->
        with {:ok, task} <- Accounts.Tasks.find(user.id, task_id) do
          Accounts.Tasks.sync_dependencies(task, depends_on_ids)
        end
      end)
    end

    field :assign_workflow, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:workflow_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id, workflow_id: wf_id}, %{context: %{current_user: user}} ->
        with {:ok, task} <- Accounts.Tasks.find(user.id, task_id),
             {:ok, workflow} <- Accounts.Workflows.get_by(user.id, conditions: [id: wf_id]) do
          TaskWorkflows.assign_workflow(task, workflow)
        end
      end)
    end

    field :move_to_step, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:step_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id, step_id: step_id}, resolution_context ->
        current_user = resolution_context.context.current_user
        api_token = resolution_context.context[:api_token]

        with :ok <- check_fsm_mutation_allowed(task_id, api_token, "moveToStep", current_user),
             {:ok, task} <- Accounts.Tasks.find(current_user.id, task_id) do
          TaskWorkflows.move_to_step(task, step_id)
        end
      end)
    end

    @desc "Advance a task to a specific step, skipping transition validation"
    field :advance_to_step, :task do
      arg(:task_id, non_null(:uuid4))
      arg(:step_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id, step_id: step_id}, resolution_context ->
        current_user = resolution_context.context.current_user
        api_token = resolution_context.context[:api_token]

        with :ok <- check_fsm_mutation_allowed(task_id, api_token, "advanceToStep", current_user),
             {:ok, task} <- Accounts.Tasks.find(current_user.id, task_id) do
          TaskWorkflows.advance_to_step(task, step_id)
        end
      end)
    end

    @desc "Stop the running TaskOrchestrator for a task. Idempotent."
    field :stop_orchestrator, :task do
      arg(:task_id, non_null(:uuid4))

      resolve(fn %{task_id: task_id}, %{context: %{current_user: user}} ->
        with {:ok, task} <- Accounts.Tasks.find(user.id, task_id) do
          Sacrum.Orchestrator.stop(task_id)
          {:ok, task}
        end
      end)
    end
  end

  input_object :task_section_input do
    field :id, :uuid4
    field :section_type, :string
    field :content, :string
    field :section_order, :integer
    field :done, :boolean
    field :done_at, :datetime
  end

  input_object :task_section_create_input do
    field :section_type, non_null(:string)
    field :content, non_null(:string)
    field :section_order, :integer
    field :done, :boolean
    field :done_at, :datetime
  end

  defp task_key(%Project{} = project, %{number: number}), do: Project.task_key(project, number)
  defp task_key(_project, _task), do: nil

  defp resolve_task_artifacts(task, _args, %{
         context: %{current_user: user}
       }) do
    artifacts =
      Accounts.Artifacts.list_for_subject(user.id, task.project_id, "task", task.id)

    {:ok, artifacts}
  end

  defp check_fsm_mutation_allowed(task_id, api_token, mutation_name, user) do
    has_active_orchestrator = Registry.lookup(TaskRegistry, task_id) != []
    is_daemon_token = daemon_scoped_token?(api_token)

    if has_active_orchestrator or is_daemon_token do
      caller_identity = get_caller_identity(api_token, user)

      Logger.warning(
        "[GraphQL.TaskType] FSM mutation rejected: task_id=#{task_id} mutation=#{mutation_name} has_active_orchestrator=#{has_active_orchestrator} is_daemon_token=#{is_daemon_token} caller=#{caller_identity}"
      )

      {:error,
       message: "Cannot #{mutation_name} for task with active orchestrator or daemon-scoped token"}
    else
      :ok
    end
  end

  defp daemon_scoped_token?(api_token) when is_map(api_token) do
    scopes = Map.get(api_token, :scopes, [])
    "daemon" in scopes
  end

  defp daemon_scoped_token?(_), do: false

  defp get_caller_identity(api_token, user) when is_map(api_token) do
    token_name = Map.get(api_token, :name, "unknown")
    "#{user.email} via token:#{token_name}"
  end

  defp get_caller_identity(_, user) do
    user.email
  end
end
