defmodule Sacrum.Capabilities do
  @moduledoc """
  Names and versions shared by placement policies and daemon evidence.

  A name is an opaque identifier. Paths, shell commands and recognizable
  credentials are not names, so neither side can use one to carry them.
  """
  alias Sacrum.TaskRuns.Redaction

  @name ~r/\A[a-z0-9][a-z0-9._+-]{0,63}\z/
  @version ~r/\A[0-9]{1,9}(?:\.[0-9]{1,9}){0,3}\z/

  @doc "Trims and lowercases a name, rejecting anything that is not an identifier."
  @spec normalize_name(term()) :: {:ok, String.t()} | :error
  def normalize_name(name) when is_binary(name) and byte_size(name) <= 256 do
    with true <- String.valid?(name),
         {_, false} <- Redaction.redact(name),
         normalized = name |> String.trim() |> String.downcase(),
         true <- Regex.match?(@name, normalized) do
      {:ok, normalized}
    else
      _ -> :error
    end
  end

  def normalize_name(_), do: :error

  @doc "Whether the value is one to four dot-separated whole numbers."
  @spec version?(term()) :: boolean()
  def version?(version), do: is_binary(version) and Regex.match?(@version, version)

  @doc "Compares valid versions by component. Missing components count as zero."
  @spec compare_versions(String.t(), String.t()) :: :lt | :eq | :gt
  def compare_versions(left, right) do
    case {components(left), components(right)} do
      {same, same} -> :eq
      {left, right} when left < right -> :lt
      _ -> :gt
    end
  end

  defp components(version) do
    version
    |> String.split(".")
    |> Enum.map(&String.to_integer/1)
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == 0))
    |> Enum.reverse()
  end
end
