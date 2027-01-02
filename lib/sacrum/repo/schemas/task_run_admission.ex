defmodule Sacrum.Repo.Schemas.TaskRunAdmission do
  @moduledoc """
  Why an active TaskRun could not be admitted at its last check.

  The placement fields are the inputs observed before that check, so a later
  difference means the decision is worth repeating.
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key false

  embedded_schema do
    field :code, :string
    field :assigned_daemon_id, :binary_id
    field :assigned_location_id, :binary_id
    field :expected_daemon_id, :binary_id
    field :expected_location_id, :binary_id
    field :expected_daemon_status, :string
    field :pinned_location_id, :binary_id
    field :blocker_task_ids, {:array, :binary_id}, default: []
    embeds_many :blocking_steps, Sacrum.Repo.Schemas.BlockingStep
    field :unmet, {:array, :string}, default: []
    field :recorded_at, :utc_datetime_usec
  end
end
