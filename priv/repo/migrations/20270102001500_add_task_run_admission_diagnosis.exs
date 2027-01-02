defmodule Sacrum.Repo.Migrations.AddTaskRunAdmissionDiagnosis do
  use Ecto.Migration

  def change do
    alter table(:task_runs) do
      add :admission_diagnosis, :map
    end
  end
end
