defmodule Sacrum.Orchestrator.StructuredInference do
  @moduledoc """
  Result contract for `structured_inference` executions.

  A provider harness completes the execution with an output string encoding
  the provider's answers map, keyed by question id, exactly as the provider
  returned it. The answers must satisfy the schema derived from the questions
  in the execution's rendered config (`WorkflowStep.output_schema/1`); a
  conforming result is stored unchanged in `StepExecution.output`, and a
  non-conforming one fails the execution instead of being stored as
  successful output.
  """

  alias Sacrum.Orchestrator.OutputValidator
  alias Sacrum.Repo.Schemas.{StepExecution, WorkflowStep}

  @max_output_bytes 1_048_576

  @doc """
  Prepares a `StepExecution` update. For structured_inference executions an
  update that completes the execution, or changes a completed execution's
  output, carries a harness result that is validated before it is stored.
  Other executions are returned unchanged.
  """
  @spec prepare_update(StepExecution.t(), map()) :: map()
  def prepare_update(%StepExecution{step_type: :structured_inference} = execution, attrs) do
    attrs = normalize_attrs(attrs)

    if completes?(execution, attrs) do
      Map.merge(attrs, complete(execution, Map.get(attrs, "output", execution.output)))
    else
      attrs
    end
  end

  def prepare_update(_execution, attrs), do: attrs

  # Internal callers use atoms, wire callers use strings. Match the atom-key
  # precedence used by StepExecutions when checking a reported completion.
  defp normalize_attrs(attrs) do
    Enum.reduce(attrs, attrs, fn
      {key, value}, acc when is_atom(key) ->
        acc |> Map.delete(key) |> Map.put(Atom.to_string(key), value)

      {_key, _value}, acc ->
        acc
    end)
  end

  defp completes?(execution, attrs) do
    Map.get(attrs, "status", execution.status) == "completed" and
      (Map.has_key?(attrs, "output") or execution.status != "completed")
  end

  @doc """
  Validates a harness result against the answers schema derived from the
  execution's rendered config and returns the attrs to store: the result
  unchanged as `output`, or a failed-status update carrying the rejection
  reason.
  """
  @spec complete(WorkflowStep.with_config(), term()) :: map()
  def complete(execution, raw_output) do
    with {:ok, schema} <- fetch_schema(execution),
         :ok <- check_size(raw_output),
         {:ok, _answers} <- OutputValidator.decode_and_validate(raw_output, schema) do
      %{"output" => raw_output}
    else
      {:error, reason} ->
        %{"status" => "failed", "output" => "structured output rejected: #{message(reason)}"}
    end
  end

  defp fetch_schema(execution) do
    case WorkflowStep.output_schema(execution) do
      schema when is_map(schema) -> {:ok, schema}
      nil -> {:error, "execution config is missing questions"}
    end
  end

  defp check_size(raw) when is_binary(raw) and byte_size(raw) <= @max_output_bytes, do: :ok

  defp check_size(raw) when is_binary(raw),
    do: {:error, "answers exceed #{@max_output_bytes} bytes"}

  defp check_size(_raw), do: {:error, "answers are missing"}

  defp message(%Jason.DecodeError{}), do: "answers must be valid JSON"

  defp message({:validation_failed, errors}),
    do: "answers " <> Enum.map_join(errors, "; ", &OutputValidator.format_error/1)

  defp message({:invalid_schema, _}), do: "answers schema is invalid"
  defp message(reason) when is_binary(reason), do: reason
end
