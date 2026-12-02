defmodule Sacrum.Orchestrator.ScriptRenderer do
  @moduledoc "Strict Liquid rendering for daemon-owned execute scripts."

  alias Sacrum.Orchestrator.ScriptRenderer.Interpolation

  @spec render(term(), term()) :: {:ok, String.t()} | {:error, map()}
  def render(script, context) when is_binary(script) and is_map(context) do
    case Solid.parse(script) do
      {:ok, template} ->
        render_template(guard_interpolations(template), context)

      {:error, error} ->
        render_error(:parse, [error])
    end
  end

  def render(_script, _context),
    do: diagnostic(:render, "expected a script string and a context map")

  defp render_template(template, context) do
    case Solid.render(template, context, strict_variables: true, strict_filters: true) do
      {:ok, result, []} -> validate_rendered_script(IO.iodata_to_binary(result))
      {:ok, _partial, errors} -> render_error(:render, errors)
      {:error, errors, _partial} -> render_error(:render, errors)
    end
  rescue
    error in Protocol.UndefinedError ->
      # Solid filters and map iteration can stringify a collection before an
      # output node receives its value. Only translate that conversion failure.
      if error.protocol == String.Chars and (is_map(error.value) or is_list(error.value)) do
        diagnostic(:render, "object and array values cannot be converted to script text")
      else
        reraise error, __STACKTRACE__
      end
  end

  # Guard Liquid output nodes only: lists/maps can still be used in loops and
  # conditions, but cannot be converted implicitly to script source text.
  defp guard_interpolations(%Solid.Object{} = object), do: %Interpolation{object: object}

  defp guard_interpolations(%Solid.Tags.EchoTag{object: object}),
    do: %Interpolation{object: object}

  defp guard_interpolations(%Solid.Tags.CycleTag{} = tag), do: %Interpolation{object: tag}

  defp guard_interpolations(value) when is_map(value),
    do: Map.new(:maps.to_list(value), fn {key, nested} -> {key, guard_interpolations(nested)} end)

  defp guard_interpolations(value) when is_list(value),
    do: Enum.map(value, &guard_interpolations/1)

  defp guard_interpolations(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&guard_interpolations/1) |> List.to_tuple()

  defp guard_interpolations(value), do: value

  defp validate_rendered_script(script) do
    if String.trim(script) == "" do
      diagnostic(:render, "must not render to an empty script")
    else
      {:ok, script}
    end
  end

  defp render_error(stage, errors) do
    diagnostic(stage, Enum.map_join(errors, "; ", &Exception.message/1))
  end

  defp diagnostic(stage, message),
    do:
      {:error,
       %{code: :step_config_render_failed, stage: stage, path: "$.script", message: message}}
end
