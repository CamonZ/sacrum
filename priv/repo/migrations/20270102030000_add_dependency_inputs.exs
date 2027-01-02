defmodule Sacrum.Repo.Migrations.AddDependencyInputs do
  use Ecto.Migration

  def change do
    alter table(:tasks) do
      add :published_revisions, {:array, :string}, null: false, default: []
    end

    alter table(:task_dependencies) do
      add :input, :string, null: false, default: "source"
      add :artifact_name, :string
    end

    create constraint(:task_dependencies, :input_is_complete,
             check:
               "input IN ('source', 'control', 'artifact') AND " <>
                 "(input = 'artifact') = (artifact_name IS NOT NULL)"
           )
  end
end
