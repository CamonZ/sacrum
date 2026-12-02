defmodule Sacrum.Orchestrator.Routing.WaitChildren.ChildRunsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.Routing.WaitChildren.ChildRuns
  alias Sacrum.Repo.Schemas.{Task, TaskRun}

  property "only dispatchable runs owned by this parent and trigger can be reused" do
    check all(
            status <- member_of(TaskRun.statuses()),
            ownership <- member_of([:owned, :other_parent, :other_root, :manual]),
            trigger <- member_of([:missing, :matching, :stale]),
            nested? <- boolean()
          ) do
      child = %Task{id: Ecto.UUID.generate()}

      parent = %TaskRun{
        id: Ecto.UUID.generate(),
        root_task_run_id: if(nested?, do: Ecto.UUID.generate())
      }

      root = parent.root_task_run_id || parent.id
      trigger_id = Ecto.UUID.generate()
      stale = Ecto.UUID.generate()

      {parent_id, root_id} =
        %{
          owned: {parent.id, root},
          other_parent: {stale, root},
          other_root: {parent.id, stale},
          manual: {nil, nil}
        }[ownership]

      run = %TaskRun{
        id: Ecto.UUID.generate(),
        task_id: child.id,
        status: status,
        parent_task_run_id: parent_id,
        root_task_run_id: root_id,
        triggered_by_step_execution_id:
          %{missing: nil, matching: trigger_id, stale: stale}[trigger],
        entry_session: %{"mode" => "fresh"}
      }

      session = %{"mode" => "fresh"}

      assert {:ok, [{^child, {:insert, attrs}}]} =
               ChildRuns.plan_reconciliation([child], [], parent, {trigger_id, session})

      assert attrs == %{
               status: :queued,
               parent_task_run_id: parent.id,
               root_task_run_id: root,
               triggered_by_step_execution_id: trigger_id,
               entry_session: session
             }

      result = ChildRuns.plan_reconciliation([child], [run], parent, {trigger_id, nil})

      cond do
        ownership == :manual ->
          assert result == {:error, {:child_task_run_has_manual_root, run.id}}

        ownership != :owned or trigger == :stale ->
          assert result == {:error, {:child_task_run_lineage_conflict, run.id}}

        status not in [:queued, :waiting, :executing] ->
          assert result == {:error, {:task_run_not_dispatchable, status}}

        true ->
          assert {:ok, [{^child, operation}]} = result

          reconciled =
            case operation do
              {:keep, kept} -> kept
              {:update, changeset} -> Ecto.Changeset.apply_changes(changeset)
            end

          assert reconciled == %{run | triggered_by_step_execution_id: trigger_id}
      end
    end
  end
end
