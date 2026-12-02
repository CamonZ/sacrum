defmodule Sacrum.Orchestrator.ScriptRenderer.Interpolation do
  @moduledoc false
  @type t :: %__MODULE__{object: %Solid.Object{} | %Solid.Tags.CycleTag{}}
  defstruct [:object]
end

defimpl Solid.Renderable, for: Sacrum.Orchestrator.ScriptRenderer.Interpolation do
  alias Sacrum.Orchestrator.ScriptRenderer.Interpolation

  @impl true
  @spec render(Interpolation.t(), Solid.Context.t(), keyword()) ::
          {iodata(), Solid.Context.t()}
  def render(%Interpolation{object: %Solid.Tags.CycleTag{} = tag}, context, options) do
    {context, argument} = Solid.Context.run_cycle(context, tag.name, tag.values)

    render(
      %Interpolation{object: %Solid.Object{loc: tag.loc, argument: argument, filters: []}},
      context,
      options
    )
  end

  def render(%Interpolation{object: object}, context, options) do
    {:ok, value, context} = Solid.Argument.get(object.argument, context, object.filters, options)

    if is_map(value) or is_list(value) do
      error = %Solid.ArgumentError{
        loc: object.loc,
        message:
          "object and array values are available in context for daemon variable binding; they cannot be interpolated into script source"
      }

      {[], Solid.Context.put_errors(context, error)}
    else
      {:ok, result, context} =
        Solid.Argument.render(%Solid.Literal{value: value, loc: object.loc}, context, [], options)

      {result, context}
    end
  end
end
