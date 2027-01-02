defmodule Sacrum.Orchestrator.Routing.WaitChildren.ChildRuns do
  @moduledoc """
  Plans child run creation and lineage reconciliation against one set of active runs.
  New runs inherit the entry session. Existing runs keep their original session.
  """

  alias Ecto.Multi
  alias Sacrum.Repo.Schemas.{Task, TaskRun}
  alias Sacrum.Repo.TaskRuns
  alias Sacrum.TaskRuns.Status

  @type operation :: {:insert, map()} | {:update, Ecto.Changeset.t()} | {:keep, TaskRun.t()}

  @spec plan_reconciliation([Task.t()], [TaskRun.t()], TaskRun.t(), {binary(), map() | nil}) ::
          {:ok, [{Task.t(), operation()}]} | {:error, term()}
  def plan_reconciliation(children, active_runs, parent, {trigger_id, session}) do
    by_task = Map.new(active_runs, &{&1.task_id, &1})

    children
    |> Enum.reduce_while({:ok, []}, fn child, {:ok, acc} ->
      case plan_child(by_task[child.id], parent, trigger_id, session) do
        {:ok, op} -> {:cont, {:ok, [{child, op} | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reverse} -> {:ok, Enum.reverse(reverse)}
      error -> error
    end
  end

  defp plan_child(nil, parent, trigger_id, session) do
    {:ok,
     {:insert,
      %{
        status: :queued,
        parent_task_run_id: parent.id,
        root_task_run_id: parent.root_task_run_id || parent.id,
        triggered_by_step_execution_id: trigger_id,
        entry_session: session
      }}}
  end

  defp plan_child(run, parent, trigger_id, _session) do
    cond do
      is_nil(run.parent_task_run_id) and is_nil(run.root_task_run_id) ->
        {:error, {:child_task_run_has_manual_root, run.id}}

      run.parent_task_run_id != parent.id or
        run.root_task_run_id != (parent.root_task_run_id || parent.id) or
          run.triggered_by_step_execution_id not in [nil, trigger_id] ->
        {:error, {:child_task_run_lineage_conflict, run.id}}

      true ->
        with {:ok, run} <- Status.validate_dispatchable(run) do
          {:ok, trigger_operation(run, trigger_id)}
        end
    end
  end

  defp trigger_operation(%{triggered_by_step_execution_id: nil} = run, trigger_id),
    do: {:update, TaskRun.lineage_changeset(run, %{triggered_by_step_execution_id: trigger_id})}

  defp trigger_operation(run, _trigger_id), do: {:keep, run}

  @doc "Adds each planned write to the caller's transaction."
  @spec append_plan(Multi.t(), [{Task.t(), operation()}]) :: Multi.t()
  def append_plan(multi, plan) do
    Enum.reduce(plan, multi, fn {child, op}, acc ->
      name = {:child_run, child.id}

      case op do
        {:insert, attrs} ->
          append_insert(acc, name, child, attrs)

        {:update, changeset} ->
          Multi.update(acc, name, changeset)

        {:keep, run} ->
          Multi.put(acc, name, run)
      end
    end)
  end

  defp append_insert(multi, name, child, attrs) do
    run = %TaskRun{user_id: child.user_id, project_id: child.project_id, task_id: child.id}

    multi
    |> Multi.insert(name, TaskRun.create_changeset(run, attrs))
    |> Multi.run({:publication, child.id}, fn _, _ ->
      {:ok, TaskRuns.withdraw_publication(child.id)}
    end)
  end
end
