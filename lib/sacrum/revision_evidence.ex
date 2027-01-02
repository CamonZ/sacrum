defmodule Sacrum.RevisionEvidence do
  @moduledoc """
  Expiring observations of the commits a daemon can read in a project's checkouts.

  A listed commit is present on the machine. An omitted one is not proven. The
  shape is closed like `Sacrum.CapabilityEvidence`, which also dates and expires
  these entries.
  """
  alias Sacrum.CapabilityEvidence

  @version 1
  @max_ttl_seconds 300
  @max_entries 128
  @object_id ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/

  @type entry :: %{
          project_id: Ecto.UUID.t(),
          revision: String.t(),
          status: :ready | :stale
        }

  @type report :: %{ttl_seconds: pos_integer(), entries: [entry()]}
  @type t :: %{entries: [entry()], reported_at: DateTime.t(), expires_at: DateTime.t()}

  @spec version() :: pos_integer()
  def version, do: @version

  @doc "Whether the value is a full, lowercase Git commit ID."
  @spec revision?(term()) :: boolean()
  def revision?(value), do: is_binary(value) and Regex.match?(@object_id, value)

  @spec parse(term()) :: {:ok, report() | nil} | {:error, :invalid_report}
  def parse(nil), do: {:ok, nil}

  def parse(%{"version" => @version, "ttl_seconds" => ttl, "entries" => entries} = evidence)
      when map_size(evidence) == 3 and is_integer(ttl) and ttl in 1..@max_ttl_seconds and
             is_list(entries) and length(entries) <= @max_entries do
    parsed = Enum.map(entries, &parse_entry/1)

    if :error in parsed or parsed != Enum.uniq(parsed),
      do: {:error, :invalid_report},
      else: {:ok, %{ttl_seconds: ttl, entries: parsed}}
  end

  def parse(_), do: {:error, :invalid_report}

  @doc "Dates a parsed report from its receipt."
  @spec receive(report(), DateTime.t()) :: t()
  defdelegate receive(report, now), to: CapabilityEvidence

  @doc "Why the evidence does not prove access to a commit, or nil when it does."
  @spec problem(t() | nil, Ecto.UUID.t(), String.t(), DateTime.t()) :: String.t() | nil
  def problem(nil, _project_id, _revision, _now), do: "not reported"

  def problem(evidence, project_id, revision, now) do
    %{entries: entries} = CapabilityEvidence.at(evidence, now)

    case Enum.find(entries, &(&1.project_id == project_id and &1.revision == revision)) do
      nil -> "missing"
      %{status: :stale} -> "stale"
      %{status: :ready} -> nil
    end
  end

  defp parse_entry(%{"project_id" => project_id, "revision" => revision} = entry)
       when map_size(entry) == 2 do
    with true <- revision?(revision),
         {:ok, project_id} <- Ecto.UUID.cast(project_id) do
      %{project_id: project_id, revision: revision, status: :ready}
    else
      _ -> :error
    end
  end

  defp parse_entry(_), do: :error
end
