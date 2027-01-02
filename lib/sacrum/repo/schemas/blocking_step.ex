defmodule Sacrum.Repo.Schemas.BlockingStep do
  @moduledoc """
  A workflow step that a machine cannot launch, with the exact combination it
  needs and why the machine's evidence does not cover it.
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key false

  embedded_schema do
    field :task_id, :binary_id
    field :workflow_id, :binary_id
    field :workflow_name, :string
    field :step_id, :binary_id
    field :step_name, :string
    field :operation, :string
    field :harness, :string
    field :provider, :string
    field :model, :string
    field :problem, :string
  end

  @doc "Names the combination in the vocabulary of placement requirements."
  @spec requirement(t()) :: String.t()
  def requirement(%__MODULE__{} = step) do
    for(
      {kind, name} when is_binary(name) <- [
        harness: step.harness,
        provider: step.provider,
        model: step.model
      ],
      do: "#{kind}:#{name}"
    )
    |> Enum.join(" ")
  end
end
