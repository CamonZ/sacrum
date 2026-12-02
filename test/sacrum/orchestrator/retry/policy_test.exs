defmodule Sacrum.Orchestrator.Retry.PolicyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sacrum.Orchestrator.Retry.Policy

  test "defaults give the first attempt 100ms and large retry budgets saturate at the cap" do
    assert Policy.decide(1, nil) == {:retry, 100}
    assert Policy.decide(1_000_000_000, nil, max_attempts: 1_000_000_001) == {:retry, 5_000}
  end

  property "transient failures follow capped exponential windows until the last attempt" do
    check all(
            base <- integer(1..250),
            cap <- one_of([integer(1..10_000), integer(1..base)]),
            budget <- integer(1..15),
            seed <- non_negative_integer(),
            code <- member_of([nil, "transient", "rate_limited", "unavailable"])
          ) do
      opts = [
        base_ms: base,
        cap_ms: cap,
        max_attempts: budget,
        jitter: fn width -> 1 + rem(seed, width) end
      ]

      for attempt <- 1..(budget + 1) do
        if attempt < budget do
          high = min(base * Integer.pow(2, attempt - 1), cap)
          low = min(high, max(base, div(high, 2)))
          expected = low + rem(seed, high - low + 1)
          assert Policy.decide(attempt, code, opts) == {:retry, expected}
          assert expected in min(base, cap)..cap
        else
          assert Policy.decide(attempt, code, opts) == {:stop, :exhausted}
        end
      end
    end
  end

  property "permanent and ambiguous outcomes never replay, even with budget left" do
    check all(
            attempt <- integer(1..10),
            budget <- integer(1..10)
          ) do
      opts = [max_attempts: budget, jitter: fn _ -> flunk("terminal decisions used jitter") end]

      for code <- [
            "invalid_schema",
            "step_config_render_failed",
            "invalid_structured_output",
            "unknown_code"
          ] do
        assert Policy.decide(attempt, code, opts) == {:stop, :permanent}
      end

      for code <- ["uncertain_outcome", "timeout_after_submission"] do
        assert Policy.decide(attempt, code, opts) == {:stop, :uncertain}
      end
    end
  end
end
