defmodule Sacrum.Repo.Migrations.MarkAdvancedStepExecutions do
  use Ecto.Migration

  def change do
    alter table(:step_executions) do
      add :advanced_at, :utc_datetime_usec
    end
  end
end
