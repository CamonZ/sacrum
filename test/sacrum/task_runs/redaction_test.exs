defmodule Sacrum.TaskRuns.RedactionTest do
  @moduledoc """
  Secrets are generated apart from the text around them, so the oracle never
  parses: the secret must be gone and the surrounding text must remain.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.TaskRuns.Redaction

  @mask "[REDACTED]"

  property "a credential never survives and unrelated text is unchanged" do
    check all(
            {before_text, secret, after_text} <- {prose(), secret(), prose()},
            {left, right} <- member_of(shapes()),
            token <- member_of(["sac_", "sacd_", "ghp_", "sk-", "xoxb-"]),
            nested <- member_of([& &1, &[&1], &%{"prompt" => &1}, &%{"a" => [%{"b" => &1}]}])
          ) do
      for {value, expected} <- [
            {left <> secret <> right, left <> @mask <> right},
            {token <> secret, @mask}
          ] do
        text = Enum.join([before_text, value, after_text], "\n")
        masked = Enum.join([before_text, expected, after_text], "\n")

        assert Redaction.redact(nested.(text)) == {nested.(masked), true}
        assert {^masked, false} = Redaction.redact(masked)
      end
    end
  end

  property "values under credential names and flags are masked, other values are kept" do
    check all(
            key <-
              member_of(~w(password api_key apiKey client_secret session_token Authorization)),
            flag <- member_of(~w(--token --api-key -password --client-secret)),
            secret <- secret(),
            text <- prose()
          ) do
      input = %{key => secret, "args" => ["run", flag, secret, text], "note" => text}

      assert {%{^key => @mask, "args" => ["run", ^flag, @mask, ^text], "note" => ^text}, true} =
               Redaction.redact(input)
    end
  end

  test "daemon variable references, limits and schemas are not credentials" do
    value = %{
      "headers" => %{"Authorization" => "Bearer ${API_TOKEN}"},
      "env" => %{"API_TOKEN" => "${API_TOKEN}"},
      "max_tokens" => 4000,
      "properties" => %{"token" => %{"type" => "string"}},
      "prompt" => "Set token=${API_TOKEN} and max_tokens: 4000. Basic authentication fails."
    }

    assert Redaction.redact(value) == {value, false}
  end

  test "keys, signed tokens, quoted phrases and escaped JSON are masked" do
    key = "-----BEGIN RSA PRIVATE KEY-----\nabc\ndef\n-----END RSA PRIVATE KEY-----"

    for {input, output} <- [
          {"a #{key} b", "a #{@mask} b"},
          {"AKIAABCDEFGHIJKLMNOP", @mask},
          {"eyJhbGciOiJI.eyJzdWIiOiIx.c2lnbmF0dXJl", @mask},
          {~s(password="two words" next), ~s(password=#{@mask}" next)},
          {~S({\"token\": \"abc\"}), ~S({\"token\": [REDACTED]\"})},
          {"Authorization: Basic dXNlcjpwYXNz", "Authorization: #{@mask}"}
        ] do
      assert Redaction.redact(input) == {output, true}
    end
  end

  test "long adversarial text is masked in linear time" do
    text = String.duplicate("secret-token-", 40_000) <> " token=hunter2"
    {elapsed, {masked, true}} = :timer.tc(fn -> Redaction.redact(text) end)

    refute masked =~ "hunter2"
    assert elapsed < 5_000_000
  end

  defp secret, do: string(~c"abcdefXYZ0123456789", min_length: 20, max_length: 40)

  defp prose do
    ~w(implement the parser review keeps going naïve)
    |> member_of()
    |> list_of(max_length: 6)
    |> map(&Enum.join(&1, " "))
  end

  defp shapes do
    [
      {"password=", ""},
      {"API_KEY: ", ""},
      {"aws_secret_access_key = ", ""},
      {"curl https://host/path?token=", "&page=2"},
      {"Authorization: ", ""},
      {"use bearer ", " now"},
      {"git clone https://user:", "@example.com/repo.git"}
    ]
  end
end
