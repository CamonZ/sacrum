defmodule Sacrum.RepositoryOrigin do
  @moduledoc """
  Canonical, credential-free identity of a Git remote.

  HTTP(S), `git://`, `ssh://` and `user@host:path` spellings of one repository
  share the form `host[:port]/path`, which is itself accepted as input. An SSH
  login name is dropped. Passwords, any HTTP userinfo, queries and fragments are
  rejected because they can carry credentials.
  """

  alias Ecto.Changeset

  @max_bytes 1024
  @default_ports %{"http" => 80, "https" => 443, "ssh" => 22, "git" => 9418}

  @spec canonicalize(term()) :: {:ok, String.t()} | :error
  def canonicalize(origin) when is_binary(origin) and byte_size(origin) <= @max_bytes do
    with %{} = parts <- parse(origin),
         {:ok, port} <- port(parts),
         {:ok, path} <- path(parts["path"]) do
      {:ok, String.downcase(parts["host"]) <> port <> "/" <> path}
    else
      _ -> :error
    end
  end

  def canonicalize(_), do: :error

  @doc "Canonicalizes a changed origin. A rejected one may embed credentials, so it is dropped."
  @spec canonicalize_change(Changeset.t(), atom()) :: Changeset.t()
  def canonicalize_change(changeset, field) do
    with {:ok, origin} when is_binary(origin) <- Changeset.fetch_change(changeset, field),
         {:canonical, {:ok, canonical}} <- {:canonical, canonicalize(origin)} do
      Changeset.put_change(changeset, field, canonical)
    else
      {:canonical, :error} ->
        changeset
        |> Changeset.delete_change(field)
        |> Changeset.add_error(field, "must be a Git remote URL without credentials")

      _ ->
        changeset
    end
  end

  defp parse(origin) do
    user = "[A-Za-z0-9._-]+"
    host = "(?<host>[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)"
    port = "(?::(?<port>[0-9]{1,5}))?"
    path = "(?<path>[A-Za-z0-9._~+%-]+(?:/[A-Za-z0-9._~+%-]+)*)/*"

    Regex.named_captures(~r"\A(?<scheme>(?i:https?|git))://#{host}#{port}/+#{path}\z", origin) ||
      Regex.named_captures(
        ~r"\A(?<scheme>(?i:ssh))://(?:#{user}@)?#{host}#{port}/+#{path}\z",
        origin
      ) ||
      Regex.named_captures(~r"\A#{user}@#{host}:/*#{path}\z", origin) ||
      Regex.named_captures(~r"\A#{host}#{port}/#{path}\z", origin)
  end

  defp port(%{"port" => port} = parts) when port != "" do
    number = String.to_integer(port)

    cond do
      number not in 1..65_535 -> :error
      number == @default_ports[String.downcase(parts["scheme"] || "")] -> {:ok, ""}
      true -> {:ok, ":#{number}"}
    end
  end

  defp port(_), do: {:ok, ""}

  defp path(path) do
    path = String.replace(path, ~r"(?<=[^/])(?:\.git)+\z", "")
    if Enum.any?(String.split(path, "/"), &(&1 in [".", ".."])), do: :error, else: {:ok, path}
  end
end
