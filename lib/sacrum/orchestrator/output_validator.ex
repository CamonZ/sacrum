defmodule Sacrum.Orchestrator.OutputValidator do
  @moduledoc """
  Validates step execution output against JSON Schema definitions.
  """

  @type violation :: %{path: String.t(), message: String.t()}
  @type validation_error ::
          {:validation_failed, [violation()]}
          | {:invalid_schema, %ExJsonSchema.Schema.InvalidSchemaError{}}
          | {:invalid_schema_type, String.t()}

  @spec decode_and_validate(binary(), term()) ::
          {:ok, term()} | {:error, Jason.DecodeError.t() | validation_error()}
  def decode_and_validate(raw, schema) when is_binary(raw) do
    with {:ok, value} <- Jason.decode(raw),
         :ok <- validate_output(value, schema),
         do: {:ok, value}
  end

  @doc """
  Validates output against a step's output schema.

  Returns `:ok` if output is valid or no schema is defined,
  `{:error, reason}` if validation fails.
  """
  @spec validate_output(term(), term()) :: :ok | {:error, validation_error()}
  def validate_output(_output, nil), do: :ok

  def validate_output(output, schema) when is_map(schema) do
    with {:ok, resolved} <- resolve(schema) do
      case ExJsonSchema.Validator.validate(resolved, output) do
        :ok ->
          :ok

        {:error, errors} ->
          {:error, {:validation_failed, Enum.map(errors, &violation/1)}}
      end
    end
  end

  def validate_output(_output, _schema) do
    {:error, {:invalid_schema_type, "schema must be a map"}}
  end

  defp violation({message, "#" <> path}), do: %{path: path, message: message}

  defp violation({message, path}) when is_binary(path), do: %{path: path, message: message}

  defp resolve(schema) do
    {:ok, ExJsonSchema.Schema.resolve(schema)}
  rescue
    error in ExJsonSchema.Schema.InvalidSchemaError -> {:error, {:invalid_schema, error}}
  end

  @spec format_error(violation()) :: String.t()
  def format_error(%{path: path, message: message}), do: "##{path}: #{message}"
end
