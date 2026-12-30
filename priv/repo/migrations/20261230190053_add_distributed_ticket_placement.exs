defmodule Sacrum.Repo.Migrations.AddDistributedTicketPlacement do
  use Ecto.Migration

  def change do
    alter table(:task_runs) do
      add :distributed_tickets, :boolean, null: false, default: false
    end
  end
end
