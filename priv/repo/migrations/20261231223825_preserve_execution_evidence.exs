defmodule Sacrum.Repo.Migrations.PreserveExecutionEvidence do
  use Ecto.Migration

  def up do
    alter table(:step_executions) do
      add :source_revision, :text
    end

    # Editing a workflow must not erase what ran under its earlier definition.
    replace_step_reference("SET NULL")
  end

  def down do
    replace_step_reference("CASCADE")

    alter table(:step_executions) do
      remove :source_revision
    end
  end

  defp replace_step_reference(on_delete) do
    execute """
    ALTER TABLE step_executions
      DROP CONSTRAINT step_executions_step_id_fkey,
      ADD CONSTRAINT step_executions_step_id_fkey
        FOREIGN KEY (step_id) REFERENCES workflow_steps(id) ON DELETE #{on_delete}
    """
  end
end
