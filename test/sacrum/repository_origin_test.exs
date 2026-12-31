defmodule Sacrum.RepositoryOriginTest do
  @moduledoc """
  Builds remotes from a known host, port and path, so the expected identity
  comes from the generator and never from parsing.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.RepositoryOrigin

  property "every spelling of one repository has the same stable identity" do
    check all(
            host <- host(),
            path <- path(),
            port <- integer(1..65_535),
            suffix <- member_of(["", "/", ".git", ".git/"]),
            user <- member_of(["", "git@", "deploy-key@"])
          ) do
      identity = "#{String.downcase(host)}/#{path}"

      for remote <- [
            "https://#{host}/#{path}#{suffix}",
            "HTTPS://#{host}:443/#{path}#{suffix}",
            "http://#{host}:80/#{path}#{suffix}",
            "git://#{host}:9418/#{path}#{suffix}",
            "ssh://#{user}#{host}:22/#{path}#{suffix}",
            "git@#{host}:#{path}#{suffix}",
            identity
          ] do
        assert RepositoryOrigin.canonicalize(remote) == {:ok, identity}
      end

      if port not in [22, 80, 443, 9418] do
        ported = "#{String.downcase(host)}:#{port}/#{path}"

        assert RepositoryOrigin.canonicalize("ssh://#{user}#{host}:#{port}/#{path}#{suffix}") ==
                 {:ok, ported}

        assert RepositoryOrigin.canonicalize(ported) == {:ok, ported}
      end
    end
  end

  property "remotes that can carry credentials are rejected" do
    check all(host <- host(), path <- path(), user <- word(), secret <- word()) do
      for remote <- [
            "https://#{secret}@#{host}/#{path}",
            "https://#{user}:#{secret}@#{host}/#{path}",
            "https://:#{secret}@#{host}/#{path}",
            "https://#{user}%3A#{secret}@#{host}/#{path}",
            "https://#{user}/#{secret}@#{host}/#{path}",
            "http://#{secret}@#{host}/#{path}",
            "git://#{secret}@#{host}/#{path}",
            "ssh://#{user}:#{secret}@#{host}/#{path}",
            "#{user}:#{secret}@#{host}:#{path}",
            "#{user}:#{secret}@#{host}/#{path}",
            "https://#{host}/#{path}?access_token=#{secret}",
            "https://#{host}/#{path}##{secret}"
          ] do
        assert RepositoryOrigin.canonicalize(remote) == :error, remote
      end
    end
  end

  test "values that identify no remote repository are rejected" do
    for value <- [
          nil,
          1,
          "",
          "/srv/repo",
          "../repo",
          "C:\\repo",
          "file:///srv/repo",
          "https://example.com",
          "https://example.com/",
          "https://example.com:0/a",
          "https://example.com:65536/a",
          "https://example.com/a/../b",
          "https://example.com/a\n",
          "https://example.com/a b",
          <<255>>,
          "https://example.com/" <> String.duplicate("a", 1024)
        ] do
      assert RepositoryOrigin.canonicalize(value) == :error, inspect(value)
    end
  end

  defp host do
    map(list_of(word(), min_length: 1, max_length: 3), &Enum.join(&1, "."))
  end

  defp path do
    map(list_of(word(), min_length: 1, max_length: 4), &Enum.join(&1, "/"))
  end

  defp word, do: string([?a..?z, ?A..?Z], min_length: 1, max_length: 8)
end
