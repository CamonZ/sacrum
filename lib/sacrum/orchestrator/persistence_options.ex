defmodule Sacrum.Orchestrator.PersistenceOptions do
  @moduledoc "Validates and reads a step's optional output artifact name."

  @spec validate(term()) :: :ok | {:error, String.t()}
  def validate(nil), do: :ok
  def validate(options) when options == %{}, do: :ok

  def validate(%{"artifact" => %{"logical_name" => name} = artifact} = options)
      when map_size(options) == 1 and map_size(artifact) == 1 and is_binary(name) do
    cond do
      String.trim(name) == "" ->
        {:error, "artifact.logical_name: can't be blank"}

      String.length(name) > 255 ->
        {:error, "artifact.logical_name: must be at most 255 characters"}

      true ->
        :ok
    end
  end

  def validate(options) when is_map(options) and not is_struct(options),
    do: {:error, "expected only artifact.logical_name with a string value"}

  def validate(_options), do: {:error, "must be a map or null"}

  @spec artifact_logical_name(term()) :: String.t() | nil
  def artifact_logical_name(%{"artifact" => %{"logical_name" => name}}) when is_binary(name),
    do: name

  def artifact_logical_name(_options), do: nil
end
