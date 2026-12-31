defmodule Sacrum.Repo.Migrations.AddCheckoutInventories do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :origin, :text
    end

    create table(:checkout_inventories, primary_key: false) do
      add :user_id, :uuid, primary_key: true

      add :location_id,
          references(:daemons,
            column: :location_id,
            type: :uuid,
            with: [user_id: :user_id],
            on_delete: :delete_all
          ),
          primary_key: true

      add :generation, :uuid, null: false
      add :sequence, :integer, null: false, default: 0
      add :digest, :binary
      add :completed_at, :utc_datetime_usec
    end

    create constraint(:checkout_inventories, :digest_matches_sequence,
             check: "sequence >= 0 AND (sequence = 0) = (digest IS NULL)"
           )

    create table(:project_checkouts, primary_key: false) do
      add :user_id, :uuid, null: false

      add :project_id,
          references(:projects, type: :uuid, with: [user_id: :user_id], on_delete: :delete_all),
          primary_key: true

      add :location_id,
          references(:checkout_inventories,
            column: :location_id,
            type: :uuid,
            with: [user_id: :user_id],
            on_delete: :delete_all
          ),
          primary_key: true

      add :reported_at, :utc_datetime_usec, null: false
    end

    create index(:project_checkouts, [:user_id, :location_id])
  end
end
