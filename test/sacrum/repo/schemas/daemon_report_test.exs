defmodule Sacrum.Repo.Schemas.DaemonReportTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Repo.Schemas.DaemonReport

  test "normalizes the bounded v1 report and drops unknown fields" do
    payload = %{
      "version" => 1,
      "daemon_id" => "11111111-1111-4111-8111-111111111111",
      "daemon_version" => "  v1.2.3  ",
      "os" => "macos",
      "architecture" => "aarch64",
      "host" => "builder-1",
      "started_at" => "2026-09-17T10:00:00Z",
      "capabilities" => %{
        "providers" => %{
          "openai" => true
        },
        "harnesses" => %{"claude_code" => false}
      },
      "project_ids" => ["must-not-be-stored"]
    }

    assert {:ok, report} = DaemonReport.parse(payload)
    assert report.version == 1
    assert report.daemon_id == "11111111-1111-4111-8111-111111111111"
    assert report.daemon_version == "v1.2.3"
    assert report.os == "macos"
    assert report.architecture == "aarch64"
    assert report.host == "builder-1"
    assert report.started_at == ~U[2026-09-17 10:00:00.000000Z]

    assert report.capabilities == %{
             "providers" => %{"openai" => true},
             "harnesses" => %{"claude_code" => false}
           }

    refute inspect(report) =~ "project_ids"
  end

  test "accepts legacy version zero reports with only known fields" do
    assert {:ok, report} =
             DaemonReport.parse(%{"version" => 0, "daemon_version" => "legacy"})

    assert report.version == 0
    assert report.daemon_version == "legacy"
    assert report.capabilities == nil
  end

  test "missing version remains compatible with the original liveness shape" do
    assert {:ok, report} = DaemonReport.parse(%{})
    assert report.version == 0
    assert report.capabilities == nil
  end

  test "rejects unsupported versions, malformed values, and oversized input" do
    assert DaemonReport.parse(%{"version" => 2}) == {:error, :invalid_report}

    assert DaemonReport.parse(%{"os" => 123}) == {:error, :invalid_report}

    assert DaemonReport.parse(%{"started_at" => "not-a-datetime"}) ==
             {:error, :invalid_report}

    assert DaemonReport.parse(%{"capabilities" => "not-an-object"}) ==
             {:error, :invalid_report}

    assert DaemonReport.parse(%{"unknown" => String.duplicate("x", 32_769)}) ==
             {:error, :invalid_report}
  end

  test "merges reports into ephemeral metrics and preserves metadata on heartbeats" do
    now = ~U[2026-09-17 10:00:05Z]
    later = ~U[2026-09-17 10:00:10Z]

    assert {:ok, report} =
             DaemonReport.parse(%{
               "version" => 1,
               "daemon_version" => "v1.2.3",
               "capabilities" => %{"providers" => %{"openai" => true}}
             })

    metrics = DaemonReport.merge_metrics(report, nil, false, now)
    assert metrics.report_version == 1
    assert metrics.daemon_version == "v1.2.3"
    assert metrics.last_seen_at == now

    assert {:ok, heartbeat} = DaemonReport.parse(%{"version" => 0})
    metrics = DaemonReport.merge_metrics(heartbeat, metrics, true, later)
    assert metrics.report_version == 1
    assert metrics.daemon_version == "v1.2.3"
    assert metrics.capabilities == %{"providers" => %{"openai" => true}}
    assert metrics.last_seen_at == later
  end

  for group <- ~w(tools providers harnesses) do
    test "normalizes #{group} names and rejects blanks and collisions" do
      parse = fn names ->
        DaemonReport.parse(%{"capabilities" => %{unquote(group) => names}})
      end

      assert {:ok, report} = parse.(%{"  XCode\t" => true, "docker" => false})
      assert report.capabilities == %{unquote(group) => %{"xcode" => true, "docker" => false}}

      for invalid <- [
            %{"" => true},
            %{" \t\n" => true},
            %{"Xcode" => true, "xcode" => false},
            %{"Xcode" => true, " xcode " => true}
          ] do
        assert parse.(invalid) == {:error, :invalid_report}
      end
    end
  end

  test "bounds the length of the normalized name" do
    name = String.duplicate("X", 64)
    parse = &DaemonReport.parse(%{"capabilities" => %{"tools" => %{&1 => true}}})

    assert {:ok, report} = parse.("  #{name}  ")
    assert report.capabilities == %{"tools" => %{String.duplicate("x", 64) => true}}
    assert parse.(name <> "X") == {:error, :invalid_report}
  end

  test "the same name in different groups is not a collision" do
    capabilities = %{"providers" => %{"TypeSafe" => true}, "harnesses" => %{"typesafe" => false}}

    assert {:ok, report} = DaemonReport.parse(%{"capabilities" => capabilities})

    assert report.capabilities == %{
             "providers" => %{"typesafe" => true},
             "harnesses" => %{"typesafe" => false}
           }
  end

  @resources %{
    "version" => 1,
    "cpu_cores" => 8,
    "available_memory_mib" => 16_384,
    "free_disk_mib" => 0
  }

  test "resource observations become amounts in the units of task requests" do
    parse = &DaemonReport.parse(%{"resources" => &1})
    amounts = %{"cpu_cores" => 8, "memory_mib" => 16_384, "disk_mib" => 0}

    assert {:ok, %{resources: ^amounts}} = parse.(@resources)
    assert {:ok, %{resources: ^amounts}} = parse.(Map.put(@resources, "accelerators", %{}))
    assert {:ok, %{resources: nil}} = parse.(nil)

    assert {:ok, report} = parse.(Map.put(@resources, "accelerators", %{" CUDA " => 2}))
    assert report.resources == Map.put(amounts, "accelerator:cuda", 2)
  end

  test "incomplete, mistyped and unsupported resource observations reject the report" do
    incomplete = for field <- Map.keys(@resources), do: Map.delete(@resources, field)

    mistyped =
      for field <- ["cpu_cores", "available_memory_mib", "free_disk_mib"],
          value <- [-1, 1.5, "8", nil, true, 9_007_199_254_740_992],
          do: Map.put(@resources, field, value)

    accelerators =
      for value <- [
            [],
            %{"cuda" => -1},
            %{"cuda" => true},
            %{"" => 1},
            %{"a:b" => 1},
            %{"CUDA" => 1, "cuda" => 1},
            Map.new(1..33, &{"gpu#{&1}", 1})
          ],
          do: Map.put(@resources, "accelerators", value)

    for resources <-
          [[], Map.put(@resources, "version", 2)] ++ incomplete ++ mistyped ++ accelerators do
      assert DaemonReport.parse(%{"resources" => resources}) == {:error, :invalid_report},
             inspect(resources)
    end
  end

  # Each spelling is built from a known canonical name, so the expected result
  # never depends on the production normalization.
  property "accepts exactly the groups whose canonical names are distinct and present" do
    check all(
            group <- member_of(~w(tools providers harnesses)),
            entries <- uniq_list_of(entry(), uniq_fun: &elem(&1, 1), max_length: 6),
            max_runs: 300
          ) do
      reported = Map.new(entries, fn {_canonical, spelling, ready} -> {spelling, ready} end)
      canonical = Enum.map(entries, &elem(&1, 0))

      result = DaemonReport.parse(%{"capabilities" => %{group => reported}})

      if "" in canonical or canonical != Enum.uniq(canonical) do
        assert result == {:error, :invalid_report}
      else
        expected = Map.new(entries, fn {name, _spelling, ready} -> {name, ready} end)

        assert {:ok, report} = result
        assert Map.get(report.capabilities, group, %{}) == expected
      end
    end
  end

  defp entry do
    letters = [{"x", "X"}, {"c", "C"}, {"é", "É"}, {"_", "_"}, {"7", "7"}]
    padding = string([?\s, ?\t, ?\n, 0x00A0, 0x2003], max_length: 2)

    gen all(
          letters <-
            frequency([
              {1, constant([])},
              {9, list_of(member_of(letters), min_length: 1, max_length: 3)}
            ]),
          upper? <- list_of(boolean(), length: length(letters)),
          leading <- padding,
          trailing <- padding,
          ready <- boolean()
        ) do
      canonical = Enum.map_join(letters, &elem(&1, 0))

      spelling =
        Enum.zip_with(letters, upper?, fn {lower, upper}, upper? ->
          if upper?, do: upper, else: lower
        end)

      {canonical, Enum.join([leading, spelling, trailing]), ready}
    end
  end
end
