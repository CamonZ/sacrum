defmodule Sacrum.TaskRuns.LogHistory do
  @cursor_version 1
  @max_cursor_token_bytes 512

  @default_limit 50
  @max_limit 200
  @default_max_bytes 2 * 1024 * 1024
  @max_bytes_limit 8 * 1024 * 1024
  @default_max_entry_bytes 512 * 1024

  @default_legacy_limits [
    max_executions: 200,
    max_logs: 500,
    max_bytes: 4 * 1024 * 1024
  ]

  @type cursor :: %{
          execution_inserted_at: DateTime.t(),
          execution_id: String.t(),
          log_inserted_at: DateTime.t(),
          log_id: String.t()
        }

  @type item_cursor :: %{
          inserted_at: DateTime.t(),
          id: String.t()
        }

  @type candidate :: %{
          log_id: String.t(),
          content_bytes: non_neg_integer()
        }

  @type page_selection :: %{
          ordered_ids: [String.t()],
          fetch_ids: [String.t()],
          oversized_ids: MapSet.t(String.t()),
          has_more: boolean()
        }

  @type legacy_stats :: %{
          optional(:execution_count) => non_neg_integer(),
          optional(:log_count) => non_neg_integer(),
          optional(:total_bytes) => non_neg_integer()
        }

  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @spec max_limit() :: pos_integer()
  def max_limit, do: @max_limit

  @spec default_max_bytes() :: pos_integer()
  def default_max_bytes, do: @default_max_bytes

  @spec max_bytes_limit() :: pos_integer()
  def max_bytes_limit, do: @max_bytes_limit

  @spec default_max_entry_bytes() :: pos_integer()
  def default_max_entry_bytes, do: @default_max_entry_bytes

  @spec validate_limit(term()) :: {:ok, pos_integer()} | {:error, :invalid_limit}
  def validate_limit(nil), do: {:ok, @default_limit}

  def validate_limit(limit) when is_integer(limit) and limit in 1..@max_limit,
    do: {:ok, limit}

  def validate_limit(_limit), do: {:error, :invalid_limit}

  @spec validate_max_bytes(term()) :: {:ok, pos_integer()} | {:error, :invalid_max_bytes}
  def validate_max_bytes(nil), do: {:ok, @default_max_bytes}

  def validate_max_bytes(max_bytes)
      when is_integer(max_bytes) and max_bytes in 1..@max_bytes_limit,
      do: {:ok, max_bytes}

  def validate_max_bytes(_max_bytes), do: {:error, :invalid_max_bytes}

  @spec validate_max_entry_bytes(term(), pos_integer()) ::
          {:ok, pos_integer()} | {:error, :invalid_max_entry_bytes}
  def validate_max_entry_bytes(nil, max_bytes),
    do: {:ok, min(@default_max_entry_bytes, max_bytes)}

  def validate_max_entry_bytes(max_entry_bytes, max_bytes)
      when is_integer(max_entry_bytes) and max_entry_bytes >= 1 and max_entry_bytes <= max_bytes,
      do: {:ok, max_entry_bytes}

  def validate_max_entry_bytes(_max_entry_bytes, _max_bytes),
    do: {:error, :invalid_max_entry_bytes}

  @spec encode_cursor(cursor()) :: String.t()
  def encode_cursor(%{
        execution_inserted_at: %DateTime{} = execution_inserted_at,
        execution_id: execution_id,
        log_inserted_at: %DateTime{} = log_inserted_at,
        log_id: log_id
      })
      when is_binary(execution_id) and is_binary(log_id) do
    encode_token(%{
      "v" => @cursor_version,
      "et" => DateTime.to_iso8601(execution_inserted_at),
      "ei" => execution_id,
      "lt" => DateTime.to_iso8601(log_inserted_at),
      "li" => log_id
    })
  end

  @spec encode_run_cursor(item_cursor()) :: String.t()
  def encode_run_cursor(item), do: encode_item_cursor(item, "run")

  @spec encode_execution_cursor(item_cursor()) :: String.t()
  def encode_execution_cursor(item), do: encode_item_cursor(item, "exec")

  @spec encode_log_cursor(item_cursor()) :: String.t()
  def encode_log_cursor(item), do: encode_item_cursor(item, "log")

  defp encode_item_cursor(%{inserted_at: %DateTime{} = inserted_at, id: id}, kind)
       when is_binary(id) do
    encode_token(%{
      "v" => @cursor_version,
      "k" => kind,
      "t" => DateTime.to_iso8601(inserted_at),
      "i" => id
    })
  end

  @spec cursor_from_entry(%{step_execution: map(), session_log: map()}) :: cursor()
  def cursor_from_entry(%{step_execution: execution, session_log: log}) do
    %{
      execution_inserted_at: execution.inserted_at,
      execution_id: execution.id,
      log_inserted_at: log.inserted_at,
      log_id: log.id
    }
  end

  @spec decode_cursor(term()) :: {:ok, cursor() | nil} | {:error, :invalid_cursor}
  def decode_cursor(nil), do: {:ok, nil}

  def decode_cursor(token) do
    with {:ok, payload} <- decode_token(token) do
      parse_cursor_payload(payload)
    end
  end

  @spec decode_run_cursor(term()) :: {:ok, item_cursor() | nil} | {:error, :invalid_cursor}
  def decode_run_cursor(token), do: decode_item_cursor(token, "run")

  @spec decode_execution_cursor(term()) :: {:ok, item_cursor() | nil} | {:error, :invalid_cursor}
  def decode_execution_cursor(token), do: decode_item_cursor(token, "exec")

  @spec decode_log_cursor(term()) :: {:ok, item_cursor() | nil} | {:error, :invalid_cursor}
  def decode_log_cursor(token), do: decode_item_cursor(token, "log")

  defp decode_item_cursor(nil, _kind), do: {:ok, nil}

  defp decode_item_cursor(token, kind) do
    with {:ok, payload} <- decode_token(token) do
      parse_item_cursor_payload(payload, kind)
    end
  end

  @spec select_page([candidate()], pos_integer(), pos_integer(), pos_integer()) ::
          page_selection()
  def select_page(candidates, limit, max_bytes, max_entry_bytes)
      when is_list(candidates) and is_integer(limit) and limit > 0 and
             is_integer(max_bytes) and max_bytes > 0 and
             is_integer(max_entry_bytes) and max_entry_bytes > 0 and
             max_entry_bytes <= max_bytes do
    do_select_page(candidates, limit, max_bytes, max_entry_bytes, 0, [], [], [])
  end

  @spec legacy_limits(keyword()) :: keyword()
  def legacy_limits(opts \\ []) when is_list(opts) do
    configured = Application.get_env(:sacrum, :legacy_history_read_limits, [])
    overrides = Keyword.get(opts, :legacy_limits, [])

    @default_legacy_limits
    |> Keyword.merge(configured)
    |> Keyword.merge(overrides)
  end

  @spec exceeds_legacy_limits?(legacy_stats(), keyword()) :: boolean()
  def exceeds_legacy_limits?(stats, limits) when is_map(stats) and is_list(limits) do
    Map.get(stats, :execution_count, 0) > Keyword.fetch!(limits, :max_executions) or
      Map.get(stats, :log_count, 0) > Keyword.fetch!(limits, :max_logs) or
      Map.get(stats, :total_bytes, 0) > Keyword.fetch!(limits, :max_bytes)
  end

  defp do_select_page(
         [],
         _remaining,
         _max_bytes,
         _max_entry_bytes,
         _used,
         ordered,
         fetch,
         oversized
       ) do
    %{
      ordered_ids: Enum.reverse(ordered),
      fetch_ids: Enum.reverse(fetch),
      oversized_ids: MapSet.new(oversized),
      has_more: false
    }
  end

  defp do_select_page(_rest, 0, _max_bytes, _max_entry_bytes, _used, ordered, fetch, oversized) do
    %{
      ordered_ids: Enum.reverse(ordered),
      fetch_ids: Enum.reverse(fetch),
      oversized_ids: MapSet.new(oversized),
      has_more: true
    }
  end

  defp do_select_page(
         [%{log_id: id, content_bytes: bytes} | rest],
         remaining,
         max_bytes,
         max_entry_bytes,
         used_bytes,
         ordered,
         fetch,
         oversized
       )
       when bytes > max_entry_bytes do
    do_select_page(
      rest,
      remaining - 1,
      max_bytes,
      max_entry_bytes,
      used_bytes,
      [id | ordered],
      fetch,
      [id | oversized]
    )
  end

  defp do_select_page(
         [%{log_id: id, content_bytes: bytes} | rest],
         remaining,
         max_bytes,
         max_entry_bytes,
         used_bytes,
         ordered,
         fetch,
         oversized
       ) do
    next_bytes = used_bytes + bytes

    if next_bytes <= max_bytes do
      do_select_page(
        rest,
        remaining - 1,
        max_bytes,
        max_entry_bytes,
        next_bytes,
        [id | ordered],
        [id | fetch],
        oversized
      )
    else
      %{
        ordered_ids: Enum.reverse(ordered),
        fetch_ids: Enum.reverse(fetch),
        oversized_ids: MapSet.new(oversized),
        has_more: true
      }
    end
  end

  defp encode_token(payload) do
    payload
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp decode_token(token)
       when is_binary(token) and byte_size(token) > 0 and
              byte_size(token) <= @max_cursor_token_bytes do
    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         {:ok, payload} <- Jason.decode(raw) do
      {:ok, payload}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode_token(_token), do: {:error, :invalid_cursor}

  defp parse_cursor_payload(
         %{
           "v" => @cursor_version,
           "et" => exec_ts,
           "ei" => exec_id,
           "lt" => log_ts,
           "li" => log_id
         } = payload
       )
       when map_size(payload) == 5 and is_binary(exec_ts) and is_binary(exec_id) and
              is_binary(log_ts) and is_binary(log_id) do
    with {:ok, execution_inserted_at, 0} <- DateTime.from_iso8601(exec_ts),
         {:ok, execution_id} <- Ecto.UUID.cast(exec_id),
         {:ok, log_inserted_at, 0} <- DateTime.from_iso8601(log_ts),
         {:ok, log_id} <- Ecto.UUID.cast(log_id) do
      {:ok,
       %{
         execution_inserted_at: execution_inserted_at,
         execution_id: execution_id,
         log_inserted_at: log_inserted_at,
         log_id: log_id
       }}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp parse_cursor_payload(_payload), do: {:error, :invalid_cursor}

  defp parse_item_cursor_payload(
         %{"v" => @cursor_version, "k" => kind, "t" => ts, "i" => id} = payload,
         expected_kind
       )
       when map_size(payload) == 4 and kind == expected_kind and is_binary(ts) and is_binary(id) do
    with {:ok, inserted_at, 0} <- DateTime.from_iso8601(ts),
         {:ok, cast_id} <- Ecto.UUID.cast(id) do
      {:ok, %{inserted_at: inserted_at, id: cast_id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp parse_item_cursor_payload(_payload, _expected_kind), do: {:error, :invalid_cursor}
end
