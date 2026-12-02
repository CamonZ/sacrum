defmodule Sacrum.Orchestrator.PromptRenderer do
  @moduledoc """
  Renders Liquid prompts with permissive missing variables. Invalid templates
  return a diagnostic identifying whether parsing or rendering failed.
  """

  @type diagnostic :: %{stage: :parse | :render, message: String.t()}
  @spec render(String.t() | nil, map()) :: {:ok, String.t()} | {:error, diagnostic()}
  def render(nil, _context), do: {:ok, ""}

  def render(source, context) do
    case Solid.parse(source) do
      {:ok, template} -> render_template(template, normalize_previous_output(context))
      {:error, error} -> diagnostic(:parse, [error])
    end
  end

  defp render_template(template, context) do
    case Solid.render(template, context, strict_filters: true) do
      {:ok, result, []} -> {:ok, IO.iodata_to_binary(result)}
      {:ok, _partial, errors} -> diagnostic(:render, errors)
      {:error, errors, _partial} -> diagnostic(:render, errors)
    end
  rescue
    error in Protocol.UndefinedError -> diagnostic(:render, [error])
  end

  defp diagnostic(stage, errors) do
    {:error, %{stage: stage, message: Enum.map_join(errors, "; ", &Exception.message/1)}}
  end

  # Only the historical Liquid field is coerced. Config references see typed JSON.
  defp normalize_previous_output(%{"execution" => %{"previous_output" => output}} = context) do
    value =
      case output do
        empty when empty in [nil, false] -> ""
        scalar when is_boolean(scalar) or is_number(scalar) -> to_string(scalar)
        other -> other
      end

    put_in(context, ["execution", "previous_output"], value)
  end

  defp normalize_previous_output(context), do: context
end
