defmodule Sacrum.Repo.Schemas.TaskDependency do
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @task_scope_constraint "task_dependencies_task_scope_fkey"
  @depends_on_scope_constraint "task_dependencies_depends_on_scope_fkey"
  @task_scope_error "task must belong to the same project and user"
  @depends_on_scope_error "dependency task must belong to the same user"

  schema "task_dependencies" do
    belongs_to :task, Sacrum.Repo.Schemas.Task
    belongs_to :depends_on, Sacrum.Repo.Schemas.Task
    # Project of `task`. The blocker can belong to another project of the same user.
    belongs_to :project, Sacrum.Repo.Schemas.Project
    belongs_to :depends_on_project, Sacrum.Repo.Schemas.Project
    belongs_to :user, Sacrum.Repo.Schemas.User

    field :input, Ecto.Enum, values: [:source, :control, :artifact], default: :source
    # Logical name of an artifact on the blocker. Set only for an artifact input.
    field :artifact_name, :string

    timestamps(type: :utc_datetime_usec)
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(dep, attrs \\ %{}) do
    dep
    |> cast(attrs, [])
    |> unique_constraint([:task_id, :depends_on_id], message: "dependency already exists")
    |> check_constraint(:task_id,
      name: :no_self_dependency,
      message: "a task cannot depend on itself"
    )
    |> foreign_key_constraint(:task_id,
      name: @task_scope_constraint,
      message: @task_scope_error
    )
    |> foreign_key_constraint(:depends_on_id,
      name: @depends_on_scope_constraint,
      message: @depends_on_scope_error
    )
    |> foreign_key_constraint(:project_id)
  end

  @spec input_changeset(t(), map()) :: Ecto.Changeset.t()
  def input_changeset(dep, attrs) do
    dep
    |> change(artifact_name: nil)
    |> cast(attrs, [:input, :artifact_name])
    |> validate_required(:input)
    |> validate_artifact_name()
    |> check_constraint(:input, name: :input_is_complete)
  end

  defp validate_artifact_name(changeset) do
    if get_field(changeset, :input) == :artifact do
      changeset
      |> validate_required(:artifact_name)
      |> validate_length(:artifact_name, max: 255)
    else
      validate_change(changeset, :artifact_name, fn field, _ ->
        [{field, "is only allowed for an artifact input"}]
      end)
    end
  end
end
