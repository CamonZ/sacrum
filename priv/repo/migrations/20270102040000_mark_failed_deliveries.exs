defmodule Sacrum.Repo.Migrations.MarkFailedDeliveries do
  use Ecto.Migration

  def up do
    alter table(:step_executions) do
      add :delivery_failed, :boolean, null: false, default: false
    end

    create constraint(:step_executions, :failed_delivery_is_failed,
             check: "NOT delivery_failed OR status IS NOT DISTINCT FROM 'failed'"
           )

    # A failed delivery ended its run with itself as the cursor. A run that failed to
    # prepare a retry looks the same but ends at the accepted attempt, whose output
    # comes from the daemon.
    execute """
    UPDATE step_executions e
    SET delivery_failed = true
    FROM task_runs r
    WHERE r.id = e.task_run_id
      AND r.latest_step_execution_id = e.id
      AND r.status = 'failed'
      AND r.outcome_kind = 'dispatch_failed'
      AND e.status = 'failed'
      AND e.output LIKE 'dispatch failed: %'
    """
  end

  def down do
    alter table(:step_executions) do
      remove :delivery_failed
    end
  end
end
