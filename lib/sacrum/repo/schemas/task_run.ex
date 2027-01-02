defmodule Sacrum.Repo.Schemas.TaskRun do
  use Ecto.Schema
  import Ecto.Changeset

  alias Sacrum.TaskRuns.Status, as: TaskRunStatus

  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses TaskRunStatus.values()

  @create_fields ~w(
    task_id project_id user_id status max_concurrency started_at ended_at stop_requested_at
    latest_step_execution_id outcome_kind outcome_context parent_task_run_id root_task_run_id
    triggered_by_step_execution_id entry_session
  )a

  @update_fields ~w(
    status ended_at stop_requested_at latest_step_execution_id outcome_kind outcome_context
  )a

  @lineage_fields ~w(
    parent_task_run_id root_task_run_id triggered_by_step_execution_id
  )a

  schema "task_runs" do
    # Only the root chooses the policy. Descendants read it through root_task_run_id.
    field :distributed_tickets, :boolean, default: false
    field :actual_location_id, :binary_id
    field :actual_daemon_id, :binary_id
    field :status, Ecto.Enum, values: @statuses, default: :executing
    field :max_concurrency, :integer
    field :started_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :stop_requested_at, :utc_datetime_usec
    field :outcome_kind, :string
    field :outcome_context, :map, default: %{}
    # Set only by the engine: the session directive the run's first dispatch
    # enters with, naming the linked run that holds the conversation.
    field :entry_session, :map

    embeds_one :admission_diagnosis, Sacrum.Repo.Schemas.TaskRunAdmission, on_replace: :delete

    belongs_to :task, Sacrum.Repo.Schemas.Task
    belongs_to :project, Sacrum.Repo.Schemas.Project
    belongs_to :user, Sacrum.Repo.Schemas.User

    belongs_to :latest_step_execution, Sacrum.Repo.Schemas.StepExecution
    belongs_to :parent_task_run, __MODULE__, foreign_key: :parent_task_run_id, references: :id
    belongs_to :root_task_run, __MODULE__, foreign_key: :root_task_run_id, references: :id
    belongs_to :triggered_by_step_execution, Sacrum.Repo.Schemas.StepExecution

    has_many :child_task_runs, __MODULE__, foreign_key: :parent_task_run_id, references: :id
    has_many :step_executions, Sacrum.Repo.Schemas.StepExecution

    timestamps(type: :utc_datetime_usec)
  end

  @spec statuses() :: [atom()]
  def statuses, do: @statuses

  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(task_run, attrs) do
    task_run
    |> cast(attrs, @create_fields)
    |> put_started_at()
    |> validate_required([:task_id, :project_id, :user_id, :status, :started_at])
    |> validate_number(:max_concurrency, greater_than: 0)
    |> validate_root_max_concurrency()
    |> foreign_key_constraint(:task_id)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:latest_step_execution_id)
    |> put_lineage_constraints()
  end

  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(task_run, attrs) do
    task_run
    |> cast(attrs, @update_fields)
    |> validate_required([:status])
    |> validate_transition(task_run.status, attrs)
    |> foreign_key_constraint(:latest_step_execution_id)
  end

  defp validate_transition(changeset, source, attrs) do
    if (Map.has_key?(attrs, :status) or Map.has_key?(attrs, "status")) and
         not Keyword.has_key?(changeset.errors, :status) and
         not TaskRunStatus.legal_transition?(source, get_field(changeset, :status)) do
      add_error(changeset, :status, "cannot transition from %{source}", source: source)
    else
      changeset
    end
  end

  @spec entry_session_changeset(t(), map() | nil) :: Ecto.Changeset.t()
  def entry_session_changeset(task_run, entry_session),
    do: change(task_run, entry_session: entry_session)

  @spec admission_changeset(t(), Sacrum.Repo.Schemas.TaskRunAdmission.t()) :: Ecto.Changeset.t()
  def admission_changeset(task_run, diagnosis),
    do: task_run |> change() |> put_embed(:admission_diagnosis, diagnosis)

  @spec lineage_changeset(t(), map()) :: Ecto.Changeset.t()
  def lineage_changeset(task_run, attrs) do
    task_run
    |> cast(attrs, @lineage_fields)
    |> put_lineage_constraints()
  end

  @spec put_lineage_constraints(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  defp put_lineage_constraints(changeset) do
    changeset
    |> foreign_key_constraint(:parent_task_run_id)
    |> foreign_key_constraint(:root_task_run_id)
    |> foreign_key_constraint(:triggered_by_step_execution_id)
  end

  @spec validate_root_max_concurrency(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  defp validate_root_max_concurrency(changeset) do
    if get_field(changeset, :max_concurrency) &&
         (get_field(changeset, :parent_task_run_id) ||
            get_field(changeset, :root_task_run_id)) do
      add_error(changeset, :max_concurrency, "can only be set on a root TaskRun")
    else
      changeset
    end
  end

  @spec put_started_at(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  defp put_started_at(changeset) do
    case get_field(changeset, :started_at) do
      nil -> put_change(changeset, :started_at, DateTime.utc_now())
      _started_at -> changeset
    end
  end
end
