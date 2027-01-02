defmodule Sacrum.InferenceEvidence do
  @moduledoc """
  Expiring observations of the provider and harness pairs a daemon can launch.

  Names are the ones a workflow step uses and are matched exactly, so no alias
  or default can substitute another provider. The shape is closed like
  `Sacrum.CapabilityEvidence`, which also dates and expires these entries.
  """
  alias Sacrum.{Capabilities, CapabilityEvidence}
  alias Sacrum.Repo.Schemas.WorkflowStep
  alias Sacrum.TaskRuns.Redaction

  @version 1
  @max_ttl_seconds 300
  @max_entries 64
  @max_models 64
  @entry_fields ~w(provider harness status operations models)
  @operations ~w(llm_inference structured_inference)
  @statuses %{"ready" => :ready, "unavailable" => :unavailable, "unknown" => :unknown}
  @model ~r/\A[A-Za-z0-9][A-Za-z0-9._:\/@+\[\]-]{0,127}\z/

  @type entry :: %{
          provider: String.t(),
          harness: String.t(),
          status: :ready | :unavailable | :unknown | :stale,
          operations: [String.t()],
          models: [String.t()] | nil
        }

  @type report :: %{ttl_seconds: pos_integer(), entries: [entry()]}
  @type t :: %{entries: [entry()], reported_at: DateTime.t(), expires_at: DateTime.t()}

  @spec version() :: pos_integer()
  def version, do: @version

  @spec parse(term()) :: {:ok, report() | nil} | {:error, :invalid_report}
  def parse(nil), do: {:ok, nil}

  def parse(%{"version" => @version, "ttl_seconds" => ttl, "entries" => entries} = evidence)
      when map_size(evidence) == 3 and is_integer(ttl) and ttl in 1..@max_ttl_seconds and
             is_list(entries) and length(entries) <= @max_entries do
    parsed = Enum.map(entries, &parse_entry/1)

    if :error in parsed or repeated?(parsed, &{&1.provider, &1.harness}),
      do: {:error, :invalid_report},
      else: {:ok, %{ttl_seconds: ttl, entries: parsed}}
  end

  def parse(_), do: {:error, :invalid_report}

  @doc "Dates a parsed report from its receipt."
  @spec receive(report(), DateTime.t()) :: t()
  defdelegate receive(report, now), to: CapabilityEvidence

  @doc "Evidence as of `now`. Every status is stale once it expires."
  @spec at(t() | nil, DateTime.t()) :: t() | nil
  defdelegate at(evidence, now), to: CapabilityEvidence

  @doc """
  What a connected daemon says it can launch, or `:unreported` for a daemon that
  predates this report. One that announced the report at join has nothing ready
  until it sends one.
  """
  @spec reported(map() | nil, DateTime.t()) :: {:ok, [entry()]} | :unreported
  def reported(%{metrics: %{inference: evidence}}, now), do: {:ok, at(evidence, now).entries}
  def reported(%{reports_inference: true}, _now), do: {:ok, []}
  def reported(_session, _now), do: :unreported

  @doc "Why the entries cannot launch a step's profile, or nil when they can."
  @spec problem([entry()], WorkflowStep.execution_profile()) :: String.t() | nil
  def problem(entries, profile) do
    entry =
      Enum.find(entries, &(&1.provider == profile.provider and &1.harness == profile.harness))

    cond do
      is_nil(entry) -> "missing"
      entry.status != :ready -> Atom.to_string(entry.status)
      profile.operation not in entry.operations -> "operation_unsupported"
      not model_supported?(entry.models, profile.model) -> "model_unsupported"
      true -> nil
    end
  end

  # Without a model the daemon applies its own default for the profile.
  defp model_supported?(_models, nil), do: true
  defp model_supported?(nil, _model), do: true
  defp model_supported?(models, model), do: model in models

  defp parse_entry(%{"provider" => provider, "harness" => harness, "status" => status} = entry) do
    with [] <- Map.keys(entry) -- @entry_fields,
         {:ok, provider} <- Capabilities.normalize_name(provider),
         true <- harness in WorkflowStep.harnesses(),
         {:ok, status} <- Map.fetch(@statuses, status),
         {:ok, operations} <- parse_list(entry["operations"], &(&1 in @operations)),
         {:ok, models} <- parse_models(entry["models"]) do
      %{
        provider: provider,
        harness: harness,
        status: status,
        operations: operations,
        models: models
      }
    else
      _ -> :error
    end
  end

  defp parse_entry(_), do: :error

  defp parse_models(nil), do: {:ok, nil}
  defp parse_models(models), do: parse_list(models, &model?/1)

  defp parse_list([_ | _] = values, valid?) when length(values) <= @max_models do
    if Enum.all?(values, valid?) and not repeated?(values, & &1),
      do: {:ok, values},
      else: :error
  end

  defp parse_list(_, _), do: :error

  defp model?(model) do
    is_binary(model) and Regex.match?(@model, model) and not String.contains?(model, "://") and
      match?({_, false}, Redaction.redact(model))
  end

  defp repeated?(values, identity), do: Enum.uniq_by(values, identity) != values
end
