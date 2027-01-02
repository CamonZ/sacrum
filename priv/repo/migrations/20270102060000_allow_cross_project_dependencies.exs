defmodule Sacrum.Repo.Migrations.AllowCrossProjectDependencies do
  use Ecto.Migration

  @constraint "task_dependencies_depends_on_scope_fkey"

  def up do
    alter table(:task_dependencies) do
      add :depends_on_project_id, :binary_id
    end

    execute "UPDATE task_dependencies SET depends_on_project_id = project_id"

    # Releases without this column only add dependencies within one project.
    execute """
    CREATE FUNCTION default_dependency_target_project() RETURNS trigger AS $$
    BEGIN
      NEW.depends_on_project_id := COALESCE(NEW.depends_on_project_id, NEW.project_id);
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """

    execute """
    CREATE TRIGGER task_dependencies_default_target_project
    BEFORE INSERT ON task_dependencies
    FOR EACH ROW EXECUTE FUNCTION default_dependency_target_project()
    """

    alter table(:task_dependencies) do
      modify :depends_on_project_id, :binary_id, null: false
    end

    replace_target_constraint("depends_on_project_id")
  end

  def down do
    execute """
    DO $$
    BEGIN
      LOCK TABLE task_dependencies IN SHARE ROW EXCLUSIVE MODE;

      IF EXISTS (
        SELECT 1 FROM task_dependencies WHERE depends_on_project_id <> project_id
      ) THEN
        RAISE EXCEPTION
          'cannot restore project-local dependencies: cross-project dependencies exist';
      END IF;
    END
    $$
    """

    replace_target_constraint("project_id")

    execute "DROP TRIGGER task_dependencies_default_target_project ON task_dependencies"
    execute "DROP FUNCTION default_dependency_target_project()"

    alter table(:task_dependencies) do
      remove :depends_on_project_id
    end
  end

  defp replace_target_constraint(project_column) do
    drop constraint(:task_dependencies, @constraint)

    execute """
    ALTER TABLE task_dependencies
    ADD CONSTRAINT #{@constraint}
    FOREIGN KEY (depends_on_id, #{project_column}, user_id)
    REFERENCES tasks (id, project_id, user_id)
    ON DELETE CASCADE
    """
  end
end
