defmodule Sacrum.Repo.Migrations.AddTaskPlacementRequests do
  use Ecto.Migration

  def change do
    alter table(:tasks) do
      add :pinned_location_id, :uuid
      add :placement_requirements, {:array, :string}, default: [], null: false
    end

    # Historical identities must survive daemon deletion.
    alter table(:task_runs) do
      add :actual_location_id, :uuid
      add :actual_daemon_id, :uuid
    end
  end
end
