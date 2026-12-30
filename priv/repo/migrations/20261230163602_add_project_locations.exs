defmodule Sacrum.Repo.Migrations.AddProjectLocations do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :require_locations, :boolean, null: false, default: false
    end

    create table(:project_locations, primary_key: false) do
      add :user_id, :uuid, null: false

      add :project_id,
          references(:projects, type: :uuid, with: [user_id: :user_id], on_delete: :delete_all),
          primary_key: true

      add :location_id,
          references(:daemons,
            column: :location_id,
            type: :uuid,
            with: [user_id: :user_id],
            on_delete: :delete_all
          ),
          primary_key: true

      add :enabled, :boolean, null: false
      add :generation, :uuid, null: false
      add :ready, :boolean
      add :revision, :string
      add :sequence, :integer
      add :reported_at, :utc_datetime_usec
    end

    create index(:project_locations, [:user_id, :location_id])

    create constraint(:project_locations, :consistent_observation,
             check: """
             (reported_at IS NULL AND ready IS NULL AND sequence IS NULL AND revision IS NULL)
             OR (enabled AND reported_at IS NOT NULL AND ready IS NOT NULL AND sequence IS NOT NULL AND sequence > 0
                 AND (NOT ready OR revision IS NOT NULL))
             """
           )
  end
end
