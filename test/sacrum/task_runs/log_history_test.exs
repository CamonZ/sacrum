defmodule Sacrum.TaskRuns.LogHistoryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.TaskRuns.LogHistory

  defp uuid_gen do
    StreamData.constant(nil)
    |> StreamData.map(fn _ -> Ecto.UUID.generate() end)
  end

  defp datetime_gen do
    StreamData.integer(0..10_000_000)
    |> StreamData.map(&DateTime.add(~U[2026-12-01 00:00:00.000000Z], &1, :microsecond))
  end

  defp cursor_gen do
    StreamData.fixed_map(%{
      execution_inserted_at: datetime_gen(),
      execution_id: uuid_gen(),
      log_inserted_at: datetime_gen(),
      log_id: uuid_gen()
    })
  end

  defp item_cursor_gen do
    StreamData.fixed_map(%{
      inserted_at: datetime_gen(),
      id: uuid_gen()
    })
  end

  defp candidate_gen do
    StreamData.fixed_map(%{
      log_id: uuid_gen(),
      content_bytes: StreamData.integer(0..600)
    })
  end

  describe "cursor codec" do
    property "round-trips every valid run, execution, and log cursor and rejects cross-kind decoding" do
      check all(
              run_cursor <- cursor_gen(),
              item_cursor <- item_cursor_gen()
            ) do
        run_token = LogHistory.encode_cursor(run_cursor)
        exec_token = LogHistory.encode_execution_cursor(item_cursor)
        log_token = LogHistory.encode_log_cursor(item_cursor)

        assert {:ok, ^run_cursor} = LogHistory.decode_cursor(run_token)
        assert {:ok, ^item_cursor} = LogHistory.decode_execution_cursor(exec_token)
        assert {:ok, ^item_cursor} = LogHistory.decode_log_cursor(log_token)

        assert {:error, :invalid_cursor} = LogHistory.decode_execution_cursor(log_token)
        assert {:error, :invalid_cursor} = LogHistory.decode_log_cursor(exec_token)
        assert {:error, :invalid_cursor} = LogHistory.decode_cursor(exec_token)
        assert {:error, :invalid_cursor} = LogHistory.decode_cursor(log_token)
      end
    end

    property "rejects arbitrary non-cursor strings and non-binary terms" do
      bad_token_gen =
        StreamData.one_of([
          StreamData.string(:ascii),
          StreamData.integer(),
          StreamData.atom(:alphanumeric),
          StreamData.constant(String.duplicate("a", 600))
        ])

      check all(bad <- bad_token_gen) do
        assert {:error, :invalid_cursor} = LogHistory.decode_cursor(bad)
        assert {:error, :invalid_cursor} = LogHistory.decode_execution_cursor(bad)
        assert {:error, :invalid_cursor} = LogHistory.decode_log_cursor(bad)
      end
    end

    test "rejects tampered version, missing keys, extra keys, and non-UTC offsets" do
      base = %{
        "v" => 1,
        "et" => "2026-12-01T00:00:00.000000Z",
        "ei" => Ecto.UUID.generate(),
        "lt" => "2026-12-01T00:00:01.000000Z",
        "li" => Ecto.UUID.generate()
      }

      variants = [
        Map.put(base, "v", 2),
        Map.delete(base, "li"),
        Map.put(base, "extra", "value"),
        Map.put(base, "ei", "not-a-uuid"),
        Map.put(base, "et", "2026-12-01T00:00:00+02:00")
      ]

      assert {:ok, nil} = LogHistory.decode_cursor(nil)
      assert {:ok, nil} = LogHistory.decode_execution_cursor(nil)
      assert {:ok, nil} = LogHistory.decode_log_cursor(nil)

      for variant <- variants do
        token = variant |> Jason.encode!() |> Base.url_encode64(padding: false)
        assert {:error, :invalid_cursor} = LogHistory.decode_cursor(token)
      end
    end
  end

  describe "select_page/4" do
    property "enforces strict byte ceiling, oversized markers, limit, forward progress, and has_more" do
      check all(
              candidates <- StreamData.list_of(candidate_gen(), max_length: 25),
              limit <- StreamData.integer(1..10),
              max_bytes <- StreamData.integer(100..500),
              max_entry_bytes <- StreamData.integer(1..max_bytes)
            ) do
        selection = LogHistory.select_page(candidates, limit, max_bytes, max_entry_bytes)
        taken = Enum.take(candidates, length(selection.ordered_ids))
        by_id = Map.new(taken, &{&1.log_id, &1.content_bytes})
        fetched_bytes = Enum.sum(Enum.map(selection.fetch_ids, &Map.fetch!(by_id, &1)))

        assert selection.ordered_ids == Enum.map(taken, & &1.log_id)
        assert length(selection.ordered_ids) <= limit
        assert selection.has_more == length(selection.ordered_ids) < length(candidates)
        assert fetched_bytes <= max_bytes

        for %{log_id: id, content_bytes: bytes} <- taken do
          if bytes > max_entry_bytes do
            assert MapSet.member?(selection.oversized_ids, id)
            refute id in selection.fetch_ids
          else
            refute MapSet.member?(selection.oversized_ids, id)
            assert id in selection.fetch_ids
          end
        end

        if candidates == [] do
          assert selection.ordered_ids == []
          refute selection.has_more
        else
          assert length(selection.ordered_ids) >= 1
        end
      end
    end
  end

  describe "limits and legacy thresholds" do
    property "validates page limits and entry ceilings strictly" do
      check all(value <- StreamData.integer(-50..300)) do
        result = LogHistory.validate_limit(value)

        if value in 1..LogHistory.max_limit() do
          assert result == {:ok, value}
        else
          assert result == {:error, :invalid_limit}
        end
      end

      assert {:error, :invalid_max_entry_bytes} = LogHistory.validate_max_entry_bytes(501, 500)
      assert {:error, :invalid_max_entry_bytes} = LogHistory.validate_max_entry_bytes(0, 500)
      assert {:ok, 500} = LogHistory.validate_max_entry_bytes(500, 500)
    end

    property "exceeds_legacy_limits?/2 triggers iff any dimension exceeds its cap" do
      check all(
              exec_count <- StreamData.integer(0..10),
              log_count <- StreamData.integer(0..10),
              total_bytes <- StreamData.integer(0..500),
              max_execs <- StreamData.integer(1..5),
              max_logs <- StreamData.integer(1..5),
              max_bytes <- StreamData.integer(1..250)
            ) do
        stats = %{execution_count: exec_count, log_count: log_count, total_bytes: total_bytes}
        limits = [max_executions: max_execs, max_logs: max_logs, max_bytes: max_bytes]
        expected = exec_count > max_execs or log_count > max_logs or total_bytes > max_bytes

        assert LogHistory.exceeds_legacy_limits?(stats, limits) == expected
      end
    end
  end
end
