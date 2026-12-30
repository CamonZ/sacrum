defmodule Sacrum.Repo.Migrations.BindDaemonLocations do
  use Ecto.Migration

  def change do
    alter table(:chat_installations) do
      add :location_id, :uuid
    end

    create constraint(:chat_installations, :location_matches_installation,
             check: "location_id = id"
           )

    create unique_index(:chat_installations, [:user_id, :location_id])

    alter table(:daemons) do
      add :location_id,
          references(:chat_installations,
            column: :location_id,
            type: :uuid,
            with: [user_id: :user_id]
          )
    end

    create unique_index(:daemons, [:user_id, :location_id])
  end
end
