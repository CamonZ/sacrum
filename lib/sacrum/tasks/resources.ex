defmodule Sacrum.Tasks.Resources do
  @moduledoc """
  Parses the resource amounts a task requests and compares them with a budget.

  Amounts share one shape across requests, budgets and reservations: a map from
  resource name to a whole number of cores, MiB or accelerator devices.
  """

  @quantities ~w(cpu_cores memory_mib disk_mib)

  @type amounts :: %{String.t() => non_neg_integer()}

  @doc "Resources with a fixed name. Accelerators are named by kind."
  @spec quantities() :: [String.t()]
  def quantities, do: @quantities

  @doc """
  Separates resource requests such as `memory_mib:8192` or `accelerator:cuda:1`
  from capability requirements. Malformed and repeated requests are invalid.
  """
  @spec split([String.t()]) :: {:ok, amounts(), [String.t()]} | {:error, [String.t()]}
  def split(requirements) do
    parsed = Enum.map(requirements, &{&1, parse(&1)})
    invalid = for {requirement, :error} <- parsed, do: requirement
    requests = for {_, {:ok, name, amount}} <- parsed, do: {name, amount}
    names = Enum.map(requests, &elem(&1, 0))

    repeated =
      for {requirement, {:ok, name, _}} <- parsed,
          name in (names -- Enum.uniq(names)),
          do: requirement

    case invalid ++ repeated do
      [] -> {:ok, Map.new(requests), for({capability, :capability} <- parsed, do: capability)}
      rejected -> {:error, rejected}
    end
  end

  @doc "Combines two requests into the larger amount of each resource."
  @spec larger(amounts(), amounts()) :: amounts()
  def larger(left, right), do: Map.merge(left, right, fn _, a, b -> max(a, b) end)

  @doc "Names the requested resources that do not fit beside the reserved amounts."
  @spec shortages(amounts(), amounts(), amounts()) :: [String.t()]
  def shortages(request, reserved, budget) do
    for {name, amount} <- Enum.sort(request),
        amount + Map.get(reserved, name, 0) > Map.get(budget, name, 0),
        do: name
  end

  defp parse(requirement) do
    case requirement |> String.trim() |> String.downcase() |> String.split(":") do
      ["accelerator", name, amount] when name != "" -> request("accelerator:" <> name, amount)
      ["accelerator" | _] -> :error
      [name, amount] when name in @quantities -> request(name, amount)
      [name | _] when name in @quantities -> :error
      _ -> :capability
    end
  end

  defp request(name, amount) do
    case Integer.parse(amount) do
      {amount, ""} when amount > 0 -> {:ok, name, amount}
      _ -> :error
    end
  end
end
