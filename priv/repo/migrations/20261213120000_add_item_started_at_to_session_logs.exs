defmodule Sacrum.Repo.Migrations.AddItemStartedAtToSessionLogs do
  use Ecto.Migration

  def change do
    alter table(:session_logs) do
      add :item_started_at, :utc_datetime_usec
    end
  end
end
