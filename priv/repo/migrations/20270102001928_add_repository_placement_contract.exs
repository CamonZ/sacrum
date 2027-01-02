defmodule Sacrum.Repo.Migrations.AddRepositoryPlacementContract do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :placement_policy, :map
    end

    alter table(:tasks) do
      add :placement_additions, :map
    end

    alter table(:checkout_inventories) do
      add :repositories_expire_at, :utc_datetime_usec
    end

    create table(:project_repositories, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, :uuid, null: false

      add :project_id,
          references(:projects, type: :uuid, with: [user_id: :user_id], on_delete: :delete_all),
          null: false

      add :name, :string, null: false
      add :origin, :text, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:project_repositories, [:project_id, :name])
    create unique_index(:project_repositories, [:project_id, :origin])
    create unique_index(:project_repositories, [:id, :user_id])

    create table(:repository_checkouts, primary_key: false) do
      add :user_id, :uuid, null: false

      add :repository_id,
          references(:project_repositories,
            type: :uuid,
            with: [user_id: :user_id],
            on_delete: :delete_all
          ),
          primary_key: true

      add :location_id,
          references(:checkout_inventories,
            column: :location_id,
            type: :uuid,
            with: [user_id: :user_id],
            on_delete: :delete_all
          ),
          primary_key: true

      add :ready, :boolean
      add :revision, :string
      add :reported_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create index(:repository_checkouts, [:user_id, :location_id])

    create constraint(:repository_checkouts, :ready_has_revision,
             check: "ready IS NOT TRUE OR revision IS NOT NULL"
           )
  end
end
