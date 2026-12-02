defmodule Sacrum.MapKeys do
  @moduledoc """
  Normalizes keys in JSON-shaped attributes and serializes calendar values.
  Other structs stay opaque so downstream validators can reject unsupported
  values without exposing schema fields or silently discarding data.
  """

  @spec stringify_keys(term()) :: term()
  def stringify_keys(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def stringify_keys(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def stringify_keys(%Date{} = value), do: Date.to_iso8601(value)
  def stringify_keys(%Time{} = value), do: Time.to_iso8601(value)

  def stringify_keys(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify_keys(value)} end)

  def stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  def stringify_keys(value), do: value
end
