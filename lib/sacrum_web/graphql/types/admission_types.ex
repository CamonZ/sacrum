defmodule SacrumWeb.Graphql.Types.AdmissionTypes do
  @moduledoc "GraphQL projection of a TaskRun's current admission diagnosis."

  use Absinthe.Schema.Notation

  alias Sacrum.Repo.Schemas.TaskRun
  alias Sacrum.TaskRuns.{AdmissionReason, Status}

  enum :admission_category do
    value(:dependency, description: "Direct blockers are incomplete.")
    value(:owner_conflict, description: "Assignments disagree or name an unusable owner.")
    value(:missing_evidence, description: "A required report is absent, stale or does not match.")
    value(:health, description: "No suitable location is connected and healthy.")
    value(:capacity, description: "Slots or requested resources are in use.")
    value(:internal, description: "An unexpected failure. Its detail is in the server log.")
  end

  object :admission_diagnosis do
    description("Why an active run could not be admitted at its last check.")

    field :code, non_null(:string)

    field :category, non_null(:admission_category),
      resolve: fn row, _, _ -> {:ok, AdmissionReason.category(row.code)} end

    @desc "Daemon and location the task's workspace is assigned to."
    field :assigned_daemon_id, :uuid4
    field :assigned_location_id, :uuid4

    @desc "Daemon and location this run must use. Null when any eligible location will do."
    field :expected_daemon_id, :uuid4
    field :expected_location_id, :uuid4

    field :pinned_location_id, :uuid4

    @desc "Incomplete direct blockers. Empty unless the category is DEPENDENCY."
    field :blocker_task_ids, non_null(list_of(non_null(:uuid4)))

    @desc "Steps the location cannot launch. Empty unless the code is missing_execution_profile."
    field :blocking_steps, non_null(list_of(non_null(:blocking_step)))

    @desc """
    Repositories and capabilities the location lacks, or dependency inputs it cannot access.
    Empty unless the code is placement_policy_unmet or dependency_inputs_unavailable.
    """
    field :unmet, non_null(list_of(non_null(:string)))

    field :next_action, non_null(:string),
      resolve: fn row, _, _ -> {:ok, AdmissionReason.next_action(row.code)} end

    @desc "When false, only a changed assignment or runWorkflow on the task checks again."
    field :automatic_retry, non_null(:boolean),
      resolve: fn row, _, _ -> {:ok, AdmissionReason.automatic_retry?(row.code)} end

    @desc "When this diagnosis was first recorded. Repeated checks with the same result keep it."
    field :recorded_at, non_null(:datetime)
  end

  @doc "Finished runs have no admission to act on."
  @spec diagnosis(TaskRun.t(), map(), Absinthe.Resolution.t()) :: {:ok, struct() | nil}
  def diagnosis(run, _args, _resolution),
    do: {:ok, if(Status.active?(run.status), do: run.admission_diagnosis)}
end
