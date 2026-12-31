defmodule Sacrum.Repo.Migrations.IndexExecutionEvidence do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Serves run timeline pages and the lookup of versions an execution produced.
  def change do
    create index(:task_runs, [:user_id, :project_id, "inserted_at DESC", "id DESC"],
             concurrently: true,
             name: :task_runs_user_project_timeline_idx
           )

    for table <- [:artifacts, :artifact_revisions] do
      create index(table, [:producing_execution_id],
               concurrently: true,
               where: "producing_execution_id IS NOT NULL",
               name: :"#{table}_producer_idx"
             )
    end
  end
end
