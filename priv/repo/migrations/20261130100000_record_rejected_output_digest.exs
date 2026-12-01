defmodule Sacrum.Repo.Migrations.RecordRejectedOutputDigest do
  use Ecto.Migration

  def change do
    alter table(:step_executions), do: add(:rejected_output_digest, :binary)
  end
end
