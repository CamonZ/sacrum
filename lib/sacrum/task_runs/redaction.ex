defmodule Sacrum.TaskRuns.Redaction do
  @moduledoc """
  Masks credentials in execution evidence before it leaves the server.

  Values under credential-named keys, credential flags and assignments, and
  well-known token formats are replaced. `${NAME}` references survive because
  they name a daemon variable without revealing it. A secret written as
  ordinary prose has no recognizable shape and is not detected.
  """

  @mask "[REDACTED]"

  @name "(?:password|passwd|passphrase|secret(?:[_-]?(?:access[_-]?)?key)?|token|" <>
          "api[_-]?key|access[_-]?key|private[_-]?key|credentials?|authorization|cookie)"

  # Token names must end the key: `api_token` holds a credential, `max_tokens` a limit.
  @secret_key Regex.compile!("#{@name}$", "i")
  @secret_flag Regex.compile!("^--?[\\w-]*#{@name}$", "i")
  @reference ~r/\A(?:[A-Za-z]+ )?\$\{[A-Za-z_][A-Za-z0-9_]*\}\z/

  @quoted ~S/(?:\\"(?:[^"\\\n]|\\[^"\n])*+|"(?:[^"\\\n]|\\[^\n])*+|'[^'\n]*+/

  @patterns [
    {~r/-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)/s, @mask},
    {~r/\b(authorization(?:\\?["'])?+\s*+[:=]\s*+(?:\\?["'])?+)(?!(?:[A-Za-z]++ )?\$\{)[^\s"'\\][^\n"'\\]*+/i,
     "\\1#{@mask}"},
    {~r/\b(bearer\s++)(?!\$\{)[A-Za-z0-9._~+\/=-]{16,}+/i, "\\1#{@mask}"},
    {~r/\b([a-z][a-z0-9+.-]{0,20}:\/\/[^\s:\/@]{0,256}:)(?!\$\{)[^\s\/@]++@/i, "\\1#{@mask}@"},
    {~r/\b(?:sacd?_|gh[pousr]_|github_pat_|glpat-|xox[abeoprs]-|sk-|sk_live_|rk_live_|npm_|hf_)[A-Za-z0-9_-]{16,}+/,
     @mask},
    {~r/\bAIza[A-Za-z0-9_-]{30,}+/, @mask},
    {~r/\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/, @mask},
    {~r/\beyJ[A-Za-z0-9_-]{8,}+\.[A-Za-z0-9_-]{8,}+\.[A-Za-z0-9_-]*+/, @mask},
    {Regex.compile!(
       "(#{@name}(?:\\\\?[\"'])?+\\s*+[:=]\\s*+)(?!\\\\?[\"']?\\$\\{)" <>
         @quoted <> "|[^\\s\"',;&]++)",
       "i"
     ), "\\1#{@mask}"}
  ]

  @doc "Masks credentials in a JSON value and reports whether anything was masked."
  @spec redact(term()) :: {term(), boolean()}
  def redact(value) do
    redacted = mask(value)
    {redacted, redacted != value}
  end

  defp mask(value) when is_map(value) do
    Map.new(value, fn {key, nested} ->
      {key, if(secret_key?(key), do: mask_secret(nested), else: mask(nested))}
    end)
  end

  defp mask(value) when is_list(value), do: mask_arguments(value)

  defp mask(value) when is_binary(value) do
    Enum.reduce(@patterns, value, fn {pattern, replacement}, text ->
      Regex.replace(pattern, text, replacement)
    end)
  end

  defp mask(value), do: value

  # `["--token", "value"]` separates a credential from the flag that names it.
  defp mask_arguments([flag, value | rest]) when is_binary(flag) and is_binary(value) do
    if Regex.match?(@secret_flag, flag),
      do: [flag, mask_secret(value) | mask_arguments(rest)],
      else: [mask(flag) | mask_arguments([value | rest])]
  end

  defp mask_arguments([value | rest]), do: [mask(value) | mask_arguments(rest)]
  defp mask_arguments([]), do: []

  # A structure under a credential name, such as a JSON Schema property, is not
  # itself a credential.
  defp mask_secret(value) when is_binary(value) and value != "" do
    if Regex.match?(@reference, value), do: value, else: @mask
  end

  defp mask_secret(value) when is_number(value), do: @mask
  defp mask_secret(value), do: mask(value)

  defp secret_key?(key), do: is_binary(key) and Regex.match?(@secret_key, key)
end
