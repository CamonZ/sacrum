defmodule Sacrum.Orchestrator.Retry.Policy do
  @moduledoc """
  Decides what to do after a committed failure. Attempt one is the initial
  execution. Five total attempts permit four redispatches.

  Legacy daemon failures have no code and retain their bounded retry budget.
  Only explicitly transient codes are eligible for automatic replay. Ambiguous
  outcomes require reconciliation before another attempt can safely run.

  The delay ceiling doubles each attempt up to `:cap_ms`. The injected
  `:jitter` function samples 1..n uniformly (or deterministically in tests)
  to choose a delay in the upper half of the window, always at least the smaller of
  `:base_ms` and `:cap_ms`.
  Without a sampler the policy returns the ceiling.
  """

  @max_attempts 5
  @spec max_attempts() :: pos_integer()
  def max_attempts, do: @max_attempts

  @type decision :: {:retry, pos_integer()} | {:stop, :permanent | :uncertain | :exhausted}

  @spec decide(pos_integer(), String.t() | nil, keyword()) :: decision()
  def decide(attempt, reason, opts \\ []) when is_integer(attempt) and attempt > 0 do
    max_attempts = Keyword.get(opts, :max_attempts, @max_attempts)

    cond do
      reason in ["uncertain_outcome", "timeout_after_submission"] -> {:stop, :uncertain}
      reason not in [nil, "transient", "rate_limited", "unavailable"] -> {:stop, :permanent}
      attempt >= max_attempts -> {:stop, :exhausted}
      true -> {:retry, delay(attempt, opts)}
    end
  end

  defp delay(attempt, opts) do
    cap = Keyword.get(opts, :cap_ms, 5_000)
    base = min(Keyword.get(opts, :base_ms, 100), cap)
    jitter = Keyword.get(opts, :jitter, &Function.identity/1)
    ceiling = ceiling(base, attempt, cap)
    floor = max(base, div(ceiling, 2))

    floor + jitter.(ceiling - floor + 1) - 1
  end

  defp ceiling(delay, _attempt, cap) when delay >= cap, do: cap
  defp ceiling(delay, 1, _cap), do: delay
  defp ceiling(delay, attempt, cap), do: ceiling(delay * 2, attempt - 1, cap)
end
