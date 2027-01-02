defmodule Sacrum.Tasks.Placement do
  @moduledoc """
  Resolves and mutates the durable placement owned by a task.

  Placement is serialized by the task row. Queue-time assignment selects a
  connected, enrolled daemon, while dispatch validates the persisted owner.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias Sacrum.DaemonConnectionRegistry
  alias Sacrum.Repo
  alias Sacrum.Repo.{ProjectLocations, ProjectRepositories}
  alias Sacrum.Repo.Schemas.{Daemon, Project, StepExecution, Task, TaskRun, TaskWorkspace}
  alias Sacrum.Repo.Schemas.WorkflowStep
  alias Sacrum.TaskRuns.Status, as: TaskRunStatus
  alias Sacrum.Tasks.{ExecutionCompatibility, LocationAdmission, Resources}

  @type workspace_attrs :: map() | nil
  @type placement_update :: %{task: Task.t(), workspace: TaskWorkspace.t() | nil | :not_set}
  @active_statuses TaskRunStatus.active_statuses()

  @doc "Returns the locked, authorized workspace used by a dispatch entry point."
  @spec resolve_for_dispatch(Task.t()) ::
          {:ok, Task.t()} | {:error, LocationAdmission.rejection()}
  def resolve_for_dispatch(%Task{} = task) do
    Repo.transaction(fn -> resolve_locked!(task) end)
  end

  @doc "Same resolver for callers already inside a transaction."
  @spec resolve_locked!(Task.t()) :: Task.t()
  def resolve_locked!(%Task{} = task) do
    locked_task = lock_task!(task)

    case Task.workspace_daemon(locked_task) do
      nil ->
        Repo.rollback(:workspace_required)

      daemon_id ->
        case execution_daemon(locked_task, daemon_id) do
          {:ok, _daemon} ->
            task
            |> Map.merge(%{
              workspace: locked_task.workspace,
              workspace_daemon_id: locked_task.workspace_daemon_id
            })
            |> Task.with_legacy_worktree()

          {:error, reason} ->
            Repo.rollback(reason)
        end
    end
  end

  @doc "Validates a workspace on task creation without requiring a live daemon connection."
  @spec validate_workspace_owner(String.t() | nil, workspace_attrs()) ::
          {:ok, Daemon.t() | nil} | {:error, atom()}
  def validate_workspace_owner(user_id, workspace) do
    case TaskWorkspace.normalize(workspace) do
      nil ->
        {:ok, nil}

      %TaskWorkspace{daemon_id: nil} ->
        {:ok, nil}

      %TaskWorkspace{daemon_id: daemon_id} ->
        validate_workspace_daemon(user_id, daemon_id)

      :invalid ->
        {:error, :invalid_workspace}
    end
  end

  defp validate_workspace_daemon(user_id, daemon_id) do
    with {:ok, daemon_id} <- cast_uuid(daemon_id) do
      authorized_daemon(user_id, daemon_id)
    end
  end

  @doc "Appends placement validation and locking to a task update Multi."
  @spec append_update(Multi.t(), atom(), Task.t(), map()) :: Multi.t()
  def append_update(multi, name, %Task{} = task, attrs) do
    case workspace_update_attrs(attrs) do
      :not_set
      when not is_map_key(attrs, :pinned_location_id) and
             not is_map_key(attrs, :placement_requirements) ->
        Multi.put(multi, name, %{task: task, workspace: :not_set})

      workspace_attrs ->
        Multi.run(multi, name, fn _repo, _changes ->
          prepare_workspace_update_result(task, workspace_attrs, attrs)
        end)
    end
  end

  @doc "Appends queue-time daemon selection and task placement to a Multi."
  @spec append_queue_assignment(Multi.t(), atom(), Task.t()) :: Multi.t()
  def append_queue_assignment(multi, name, %Task{} = task) do
    prepare_name = {name, :prepare}
    task_name = {name, :task}

    multi
    |> Multi.run(prepare_name, fn _repo, _changes ->
      case prepare_queue_assignment(task) do
        {:ok, locked_task, workspace} ->
          {:ok, %{task: locked_task, workspace: workspace}}

        {:error, reason} ->
          {:error, reason}
      end
    end)
    |> Multi.update(task_name, fn %{^prepare_name => %{task: locked_task, workspace: workspace}} ->
      Task.update_changeset(locked_task, %{workspace: workspace})
    end)
  end

  defp prepare_workspace_update_result(task, workspace_attrs, attrs) do
    case prepare_workspace_update(task, workspace_attrs, attrs) do
      {:ok, locked_task, workspace} ->
        {:ok, %{task: locked_task, workspace: workspace}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp prepare_workspace_update(%Task{} = task, workspace_attrs, attrs) do
    task = lock_task!(task)

    workspace =
      if workspace_attrs == :not_set,
        do: task.workspace,
        else: desired_workspace(task, workspace_attrs)

    with :ok <- validate_mutation_state(task, workspace),
         :ok <- validate_request(task, attrs),
         :ok <- validate_workspace_transition(task, workspace),
         {:ok, _daemon} <- validate_workspace_owner(task.user_id, workspace) do
      {:ok, task, workspace}
    end
  end

  defp prepare_queue_assignment(%Task{} = task) do
    locked_task = lock_task!(task)

    case Task.workspace_daemon(locked_task) do
      nil ->
        with {:ok, daemon} <- select_connected_daemon(locked_task) do
          workspace =
            TaskWorkspace.normalize(%{
              daemon_id: daemon.id,
              worktree_path: Task.workspace_worktree(locked_task)
            })

          {:ok, locked_task, workspace}
        end

      daemon_id ->
        case execution_daemon(locked_task, daemon_id) do
          {:ok, _daemon} ->
            {:ok, locked_task, TaskWorkspace.normalize(locked_task.workspace)}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc "Validate a requested location independently of queue-time availability."
  @spec validate_request(Task.t(), map()) :: :ok | {:error, atom()}
  def validate_request(_, %{clear_workspace: true} = attrs)
      when is_map_key(attrs, :workspace) or is_map_key(attrs, :worktree),
      do: {:error, :invalid_workspace}

  def validate_request(task, attrs) do
    pin = Map.get(attrs, :pinned_location_id, task.pinned_location_id)

    cond do
      request_changed?(task, attrs, pin) and active_run?(task) ->
        {:error, :workspace_locked}

      is_nil(pin) and unowned_pinned_path?(task, attrs) ->
        {:error, :worktree_decision_required}

      is_nil(pin) ->
        :ok

      true ->
        validate_pin(task, attrs, pin)
    end
  end

  defp request_changed?(%Task{id: nil}, _, _), do: false

  defp request_changed?(task, attrs, pin) do
    pin != task.pinned_location_id or
      Map.get(attrs, :placement_requirements, task.placement_requirements) !=
        task.placement_requirements
  end

  defp unowned_pinned_path?(task, attrs) do
    task.pinned_location_id != nil and Task.workspace_daemon(task) == nil and
      Task.workspace_worktree(task) != nil and attrs[:clear_workspace] != true
  end

  defp validate_pin(task, attrs, pin) do
    workspace =
      case workspace_update_attrs(attrs) do
        :not_set -> task.workspace
        value -> desired_workspace(task, value)
      end

    with {:ok, id} <- cast_uuid(pin),
         %Daemon{id: daemon_id} <-
           Repo.get_by(Daemon, user_id: task.user_id, location_id: id, status: "active") do
      cond do
        is_nil(workspace) ->
          :ok

        Task.workspace_daemon(workspace) == daemon_id ->
          :ok

        is_nil(Task.workspace_daemon(workspace)) and
            (is_nil(task.workspace) or task.pinned_location_id == id) ->
          :ok

        true ->
          {:error, :worktree_decision_required}
      end
    else
      _ -> {:error, :daemon_not_found}
    end
  end

  defp workspace_update_attrs(%{clear_workspace: true}), do: nil

  defp workspace_update_attrs(attrs) do
    cond do
      Map.has_key?(attrs, :workspace) -> Map.get(attrs, :workspace)
      Map.has_key?(attrs, :worktree) -> %{worktree_path: Map.get(attrs, :worktree)}
      true -> :not_set
    end
  end

  defp active_run?(task) do
    Repo.exists?(
      from tr in TaskRun,
        where: tr.task_id == ^task.id and tr.status in ^@active_statuses
    )
  end

  defp validate_mutation_state(%Task{} = task, %TaskWorkspace{} = workspace) do
    if active_run?(task) and Task.workspace_daemon(task) != Task.workspace_daemon(workspace) do
      {:error, :workspace_locked}
    else
      :ok
    end
  end

  defp validate_mutation_state(%Task{} = task, nil) do
    validate_mutation_state(task, %TaskWorkspace{})
  end

  defp validate_workspace_transition(task, nil) do
    if is_nil(task.workspace), do: :ok, else: :ok
  end

  defp validate_workspace_transition(%Task{} = task, %TaskWorkspace{} = workspace) do
    current_daemon_id = Task.workspace_daemon(task)
    next_daemon_id = workspace.daemon_id
    current_path = Task.workspace_worktree(task)
    next_path = workspace.worktree_path

    cond do
      is_nil(next_daemon_id) ->
        :ok

      is_nil(current_daemon_id) and not is_nil(current_path) and is_nil(next_path) ->
        {:error, :legacy_worktree_decision_required}

      not is_nil(current_daemon_id) and current_daemon_id != next_daemon_id and is_nil(next_path) ->
        {:error, :worktree_decision_required}

      true ->
        :ok
    end
  end

  defp desired_workspace(%Task{} = task, attrs) do
    attrs
    |> workspace_attrs()
    |> normalize_desired_workspace(task)
  end

  defp workspace_attrs(nil), do: nil
  defp workspace_attrs(%{workspace: workspace}), do: workspace
  defp workspace_attrs(attrs) when is_map(attrs), do: attrs
  defp workspace_attrs(_attrs), do: nil

  defp normalize_desired_workspace(nil, _task), do: nil

  defp normalize_desired_workspace(%TaskWorkspace{} = workspace, _task) do
    TaskWorkspace.normalize(workspace)
  end

  defp normalize_desired_workspace(attrs, %Task{} = task) when is_map(attrs) do
    current_daemon_id = Task.workspace_daemon(task)
    requested_daemon_id = value_or_current(attrs, :daemon_id, current_daemon_id)

    TaskWorkspace.normalize(%{
      daemon_id: requested_daemon_id,
      worktree_path: desired_worktree_path(task, attrs, current_daemon_id, requested_daemon_id)
    })
  end

  defp desired_worktree_path(_task, attrs, _current_daemon_id, _requested_daemon_id)
       when is_map_key(attrs, :worktree_path),
       do: Map.get(attrs, :worktree_path)

  defp desired_worktree_path(task, attrs, current_daemon_id, requested_daemon_id) do
    if is_map_key(attrs, :daemon_id) and requested_daemon_id != current_daemon_id do
      nil
    else
      Task.workspace_worktree(task)
    end
  end

  defp value_or_current(attrs, key, current) do
    Map.get(attrs, key, current)
  end

  defp lock_task!(%Task{user_id: user_id, id: task_id}) do
    case Repo.one(
           from t in Task,
             where: t.id == ^task_id and t.user_id == ^user_id,
             lock: "FOR UPDATE"
         ) do
      %Task{} = task -> task
      _ -> Repo.rollback(:not_found)
    end
  end

  defp authorized_daemon(nil, _daemon_id), do: {:error, :daemon_not_found}

  defp authorized_daemon(user_id, daemon_id) do
    case Repo.get_by(Daemon, id: daemon_id, user_id: user_id) do
      %Daemon{status: "active"} = daemon -> {:ok, daemon}
      %Daemon{} -> {:error, :daemon_not_enrolled}
      nil -> {:error, :daemon_not_found}
    end
  end

  @doc "Rechecks the project policy for assigned workspaces, including legacy assignments."
  @spec execution_daemon(
          Task.t(),
          binary() | nil,
          :admission | :reserved,
          ExecutionCompatibility.launching()
        ) :: {:ok, Daemon.t()} | {:error, LocationAdmission.rejection()}
  def execution_daemon(task, daemon_id, phase \\ :admission, launching \\ nil)
  def execution_daemon(_, nil, _, _), do: {:error, :workspace_required}

  def execution_daemon(task, daemon_id, phase, launching) do
    query = from d in Daemon, where: d.id == ^daemon_id and d.user_id == ^task.user_id

    case Repo.one(eligible(query, task)) do
      {%Daemon{status: "active"}, _, _} = candidate ->
        LocationAdmission.choose([candidate], task, phase, launching)

      {%Daemon{}, _, _} ->
        {:error, :daemon_not_enrolled}

      nil ->
        {:error, :daemon_not_found}
    end
  end

  @doc "Rechecks the owner against the exact request that `run_step` would carry."
  @spec delivery_daemon(
          %{execution: StepExecution.t(), step: WorkflowStep.t(), task: Task.t()},
          binary() | nil
        ) :: {:ok, Daemon.t()} | {:error, LocationAdmission.rejection()}
  def delivery_daemon(%{execution: execution, step: step, task: task}, daemon_id),
    do: execution_daemon(task, daemon_id, :reserved, %{execution | harness: step.harness})

  defp eligible(query, task) do
    query = ProjectLocations.candidates(query, task.project_id)

    case task.pinned_location_id do
      nil -> query
      pin -> where(query, [d], d.location_id == ^pin)
    end
  end

  @doc "Resource amounts to reserve with a slot. Empty unless the project checks capabilities."
  @spec reservation(Task.t()) :: Resources.amounts()
  def reservation(%Task{} = task) do
    with {:ok, amounts, _} <- Resources.split(task.placement_requirements),
         true <-
           Repo.exists?(
             from p in Project,
               where: p.id == ^task.project_id and p.user_id == ^task.user_id,
               where: p.require_capabilities
           ) do
      Resources.larger(amounts, ProjectRepositories.effective_policy(task).resources)
    else
      _ -> %{}
    end
  end

  @doc """
  Ranks the task's candidate locations as admission would and says why each is
  rejected. An existing workspace owner is the only candidate. Reserves nothing.
  """
  @spec explain(Task.t()) :: [LocationAdmission.decision()]
  def explain(%Task{} = task) do
    owner = Task.workspace_daemon(task)
    connected = DaemonConnectionRegistry.connected_daemon_ids()

    query =
      from d in Daemon, where: d.user_id == ^task.user_id and d.status == "active", order_by: d.id

    query = if owner, do: where(query, [d], d.id == ^owner), else: query

    {reachable, offline} =
      query
      |> eligible(task)
      |> Repo.all()
      |> Enum.split_with(fn {daemon, _, _} -> daemon.id == owner or daemon.id in connected end)

    LocationAdmission.explain(reachable, task) ++
      for(
        {daemon, _, _} <- offline,
        do: %{daemon: daemon, reason: :daemon_unavailable, unmet: [], blocking_steps: []}
      )
  end

  @doc "Selects an eligible owner for an unassigned task under its placement lock."
  @spec select_connected_daemon(Task.t()) ::
          {:ok, Daemon.t()} | {:error, LocationAdmission.rejection()}
  def select_connected_daemon(%Task{user_id: user_id} = task) do
    connected_daemon_ids = DaemonConnectionRegistry.connected_daemon_ids()

    if connected_daemon_ids == [] do
      {:error, :daemon_unavailable}
    else
      query =
        from d in Daemon,
          where:
            d.user_id == ^user_id and
              d.status == "active" and
              d.id in ^connected_daemon_ids,
          order_by: [asc: d.id]

      query |> eligible(task) |> Repo.all() |> LocationAdmission.choose(task, :admission)
    end
  end

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :daemon_not_found}
    end
  end
end
