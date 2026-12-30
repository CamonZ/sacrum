defmodule Sacrum.Repo.Migrations.AddProjectCapabilityAdmission do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :require_capabilities, :boolean, null: false, default: false
    end
  end
end
