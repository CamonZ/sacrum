defmodule Sacrum.Repo.Migrations.AddTaskRunLogHistoryIndexes do
  use Ecto.Migration

  def up do
    execute("""
    CREATE INDEX task_runs_task_latest_idx
    ON task_runs (task_id, COALESCE(started_at, inserted_at) DESC, id DESC)
    """)

    execute("""
    CREATE INDEX step_executions_task_run_order_idx
    ON step_executions (task_run_id, inserted_at DESC, id DESC)
    """)

    execute("""
    CREATE INDEX session_logs_execution_order_idx
    ON session_logs (step_execution_id, inserted_at DESC, id DESC)
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS session_logs_execution_order_idx")
    execute("DROP INDEX IF EXISTS step_executions_task_run_order_idx")
    execute("DROP INDEX IF EXISTS task_runs_task_latest_idx")
  end
end
