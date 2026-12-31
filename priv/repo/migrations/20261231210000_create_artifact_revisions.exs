defmodule Sacrum.Repo.Migrations.CreateArtifactRevisions do
  use Ecto.Migration

  def up do
    alter table(:artifacts) do
      add :revision, :integer, null: false, default: 1
      add :producing_execution_id, :binary_id
    end

    create table(:artifact_revisions, primary_key: false) do
      add :artifact_id, references(:artifacts, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :revision, :integer, primary_key: true
      add :filename, :text, null: false
      add :body, :text, null: false
      add :producing_execution_id, :binary_id
      add :written_at, :utc_datetime_usec, null: false
    end

    create unique_index(:artifact_revisions, [:artifact_id, :producing_execution_id],
             where: "producing_execution_id IS NOT NULL"
           )

    execute """
    CREATE FUNCTION reject_artifact_revision_update() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'artifact revisions are immutable'
        USING ERRCODE = 'integrity_constraint_violation';
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER artifact_revisions_immutable
    BEFORE UPDATE ON artifact_revisions
    FOR EACH ROW EXECUTE FUNCTION reject_artifact_revision_update()
    """
  end

  def down do
    drop table(:artifact_revisions)
    execute "DROP FUNCTION reject_artifact_revision_update()"

    alter table(:artifacts) do
      remove :revision
      remove :producing_execution_id
    end
  end
end
