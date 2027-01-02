defmodule Sacrum.CapabilityEvidence do
  @moduledoc """
  Expiring tool and service observations in a daemon report.

  The shape is closed: an unknown field rejects the report, so probe commands,
  their output and local paths cannot pass through. Expiry counts from receipt
  on the server clock. Evidence never affects daemon health.
  """
  alias Sacrum.Capabilities

  @version 1
  @max_ttl_seconds 300
  @max_entries 128
  @entry_fields ~w(kind name status version project_id)
  @kinds %{"tool" => :tool, "service" => :service}
  @statuses %{"ready" => :ready, "unavailable" => :unavailable, "unknown" => :unknown}

  @type entry :: %{
          kind: :tool | :service,
          name: String.t(),
          status: :ready | :unavailable | :unknown | :stale,
          version: String.t() | nil,
          project_id: Ecto.UUID.t() | nil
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
    identities = Enum.map(parsed, &identity/1)

    if :error in parsed or identities != Enum.uniq(identities),
      do: {:error, :invalid_report},
      else: {:ok, %{ttl_seconds: ttl, entries: parsed}}
  end

  def parse(_), do: {:error, :invalid_report}

  @doc "Dates a parsed report from its receipt."
  @spec receive(report(), DateTime.t()) :: t()
  def receive(report, now) do
    %{
      entries: report.entries,
      reported_at: now,
      expires_at: DateTime.add(now, report.ttl_seconds)
    }
  end

  @doc "Evidence as of `now`. Every status is stale once it expires."
  @spec at(t() | nil, DateTime.t()) :: t() | nil
  def at(nil, _), do: nil

  def at(evidence, now) do
    if DateTime.before?(now, evidence.expires_at),
      do: evidence,
      else: %{evidence | entries: Enum.map(evidence.entries, &%{&1 | status: :stale})}
  end

  @doc "Projects named by a parsed report."
  @spec project_ids(report() | nil) :: [Ecto.UUID.t()]
  def project_ids(nil), do: []

  def project_ids(report),
    do: for(%{project_id: id} when is_binary(id) <- report.entries, uniq: true, do: id)

  defp parse_entry(%{"kind" => kind, "name" => name, "status" => status} = entry) do
    with [] <- Map.keys(entry) -- @entry_fields,
         {:ok, kind} <- Map.fetch(@kinds, kind),
         {:ok, name} <- Capabilities.normalize_name(name),
         {:ok, status} <- Map.fetch(@statuses, status),
         {:ok, version} <- optional(entry["version"], &cast_version/1),
         {:ok, project_id} <- optional(entry["project_id"], &Ecto.UUID.cast/1) do
      %{kind: kind, name: name, status: status, version: version, project_id: project_id}
    else
      _ -> :error
    end
  end

  defp parse_entry(_), do: :error

  defp optional(nil, _), do: {:ok, nil}
  defp optional(value, cast), do: cast.(value)

  defp cast_version(version),
    do: if(Capabilities.version?(version), do: {:ok, version}, else: :error)

  defp identity(:error), do: :error
  defp identity(entry), do: {entry.project_id, entry.kind, entry.name}
end
