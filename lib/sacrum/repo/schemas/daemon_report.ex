defmodule Sacrum.Repo.Schemas.DaemonReport do
  @moduledoc """
  Small, versioned daemon report contract.

  The report is an in-memory embedded schema, not a persisted database
  record. Unknown fields are ignored; malformed values in the known contract
  are rejected.
  """

  use Ecto.Schema

  import Ecto.Changeset
  alias Sacrum.{CapabilityEvidence, InferenceEvidence, RevisionEvidence}

  @max_payload_bytes 32_768
  @max_string_length 256
  @max_capability_entries 32
  @max_capability_name_length 64
  @supported_versions [0, 1]
  @resources_version 1
  @max_amount 9_007_199_254_740_991
  @fields ~w(version daemon_id daemon_version os architecture host started_at capabilities resources evidence inference revisions)a
  @string_fields ~w(daemon_version os architecture host)a

  defguardp is_amount(value) when is_integer(value) and value in 0..@max_amount

  @primary_key false

  embedded_schema do
    field :version, :integer, default: 0
    field :daemon_id, :binary_id
    field :daemon_version, :string
    field :os, :string
    field :architecture, :string
    field :host, :string
    field :started_at, :utc_datetime_usec
    field :capabilities, :map
    field :resources, :map
    field :evidence, :map
    field :inference, :map
    field :revisions, :map
  end

  @type t :: %__MODULE__{}

  @type metrics :: %{
          required(:report_version) => non_neg_integer(),
          required(:daemon_version) => String.t() | nil,
          required(:os) => String.t() | nil,
          required(:architecture) => String.t() | nil,
          required(:host) => String.t() | nil,
          required(:started_at) => DateTime.t() | nil,
          required(:last_seen_at) => DateTime.t() | nil,
          required(:capabilities) => map() | nil,
          optional(:evidence) => CapabilityEvidence.t(),
          optional(:inference) => InferenceEvidence.t(),
          optional(:revisions) => RevisionEvidence.t(),
          optional(:connection_status) => String.t(),
          optional(:health) => String.t(),
          optional(:health_reason) => String.t() | nil
        }

  @spec parse(term()) :: {:ok, t()} | {:error, :invalid_report}
  def parse(payload) when is_map(payload) do
    with :ok <- bounded?(payload),
         {:ok, report} <- apply_action(changeset(payload), :insert) do
      {:ok, report}
    else
      _ -> {:error, :invalid_report}
    end
  end

  def parse(_payload), do: {:error, :invalid_report}

  @spec changeset(map()) :: Ecto.Changeset.t()
  def changeset(attrs) when is_map(attrs), do: changeset(%__MODULE__{}, attrs)

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = report, attrs) when is_map(attrs) do
    report
    |> cast(attrs, @fields, empty_values: [])
    |> validate_inclusion(:version, @supported_versions)
    |> normalize_strings()
    |> validate_lengths()
    |> normalize_with(:capabilities, &normalize_capabilities/1)
    |> normalize_with(:resources, &normalize_resources/1)
    |> normalize_with(:evidence, &CapabilityEvidence.parse/1)
    |> normalize_with(:inference, &InferenceEvidence.parse/1)
    |> normalize_with(:revisions, &RevisionEvidence.parse/1)
  end

  @doc "Merges a report into the previous live metrics without retaining raw input."
  @spec merge_metrics(t(), metrics() | nil, boolean(), DateTime.t()) :: metrics()
  def merge_metrics(report, previous, heartbeat?, %DateTime{} = now) do
    metrics = previous || default_metrics()

    fields =
      report
      |> Map.take([:daemon_version, :os, :architecture, :host, :started_at, :capabilities])
      |> Enum.reject(fn {_field, value} -> is_nil(value) end)
      |> Map.new()

    fields =
      if heartbeat?,
        do: fields,
        else: Map.put(fields, :report_version, report.version)

    fields =
      if report.evidence,
        do: Map.put(fields, :evidence, CapabilityEvidence.receive(report.evidence, now)),
        else: fields

    fields =
      if report.inference,
        do: Map.put(fields, :inference, InferenceEvidence.receive(report.inference, now)),
        else: fields

    fields =
      if report.revisions,
        do: Map.put(fields, :revisions, RevisionEvidence.receive(report.revisions, now)),
        else: fields

    metrics
    |> Map.merge(fields)
    |> Map.put(:last_seen_at, now)
  end

  defp bounded?(payload) when map_size(payload) <= 64 do
    case Jason.encode(payload) do
      {:ok, encoded} when byte_size(encoded) <= @max_payload_bytes -> :ok
      _ -> {:error, :invalid_report}
    end
  end

  defp bounded?(_payload), do: {:error, :invalid_report}

  defp normalize_strings(changeset) do
    Enum.reduce(@string_fields, changeset, fn field, changeset ->
      update_change(changeset, field, &String.trim/1)
    end)
  end

  defp validate_lengths(changeset) do
    Enum.reduce(@string_fields, changeset, fn field, changeset ->
      changeset = validate_length(changeset, field, max: @max_string_length)
      validate_change(changeset, field, &reject_blank/2)
    end)
  end

  defp reject_blank(field, value) do
    if value == "", do: [{field, "can't be blank"}], else: []
  end

  defp normalize_with(changeset, field, normalize) do
    with {:ok, value} <- fetch_change(changeset, field),
         {:ok, normalized} <- normalize.(value) do
      put_change(changeset, field, normalized)
    else
      :error -> changeset
      {:error, _reason} -> add_error(changeset, field, "is invalid")
    end
  end

  defp normalize_capabilities(nil), do: {:ok, nil}

  defp normalize_capabilities(capabilities) when is_map(capabilities) do
    with drain when is_boolean(drain) <- Map.get(capabilities, "draining", false),
         {:ok, tools} <- parse_group(Map.get(capabilities, "tools"), &is_boolean/1),
         {:ok, providers} <- parse_group(Map.get(capabilities, "providers"), &is_boolean/1),
         {:ok, harnesses} <- parse_group(Map.get(capabilities, "harnesses"), &is_boolean/1) do
      result = Map.take(capabilities, ["draining"])
      result = if tools, do: Map.put(result, "tools", tools), else: result
      result = if providers, do: Map.put(result, "providers", providers), else: result
      result = if harnesses, do: Map.put(result, "harnesses", harnesses), else: result
      {:ok, result}
    else
      _ -> {:error, :invalid_report}
    end
  end

  defp normalize_capabilities(_value), do: {:error, :invalid_report}

  # Reservations are charged in the units and names of task requests.
  defp normalize_resources(nil), do: {:ok, nil}

  defp normalize_resources(
         %{
           "version" => @resources_version,
           "cpu_cores" => cpu,
           "available_memory_mib" => memory,
           "free_disk_mib" => disk
         } = resources
       )
       when is_amount(cpu) and is_amount(memory) and is_amount(disk) do
    with {:ok, accelerators} <- parse_group(resources["accelerators"], &is_amount/1),
         accelerators = accelerators || %{},
         false <- Enum.any?(accelerators, fn {name, _} -> String.contains?(name, ":") end) do
      budget = %{"cpu_cores" => cpu, "memory_mib" => memory, "disk_mib" => disk}

      {:ok, Enum.into(accelerators, budget, fn {name, n} -> {"accelerator:" <> name, n} end)}
    else
      _ -> {:error, :invalid_report}
    end
  end

  defp normalize_resources(_value), do: {:error, :invalid_report}

  defp parse_group(nil, _valid?), do: {:ok, nil}

  defp parse_group(group, valid?)
       when is_map(group) and map_size(group) <= @max_capability_entries do
    case Enum.reduce_while(group, {:ok, %{}}, &parse_entry(&1, &2, valid?)) do
      {:ok, result} when map_size(result) == 0 -> {:ok, nil}
      result -> result
    end
  end

  defp parse_group(_value, _valid?), do: {:error, :invalid_report}

  defp parse_entry({name, value}, {:ok, result}, valid?) when is_binary(name) do
    name = normalize_name(name)

    if valid?.(value) and valid_name?(name) and not is_map_key(result, name),
      do: {:cont, {:ok, Map.put(result, name, value)}},
      else: {:halt, {:error, :invalid_report}}
  end

  defp parse_entry(_entry, _acc, _valid?), do: {:halt, {:error, :invalid_report}}

  defp normalize_name(name), do: name |> String.trim() |> String.downcase()

  defp valid_name?(name),
    do: name != "" and String.length(name) <= @max_capability_name_length

  defp default_metrics do
    %{
      report_version: 0,
      daemon_version: nil,
      os: nil,
      architecture: nil,
      host: nil,
      started_at: nil,
      last_seen_at: nil,
      capabilities: nil
    }
  end
end
