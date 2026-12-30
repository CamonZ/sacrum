defmodule Sacrum.Repo.LocationExchangeConcurrencyTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Repo
  alias Sacrum.Repo.{Daemons, Users}

  test "concurrent retries and competing enrollments commit one binding" do
    location = Ecto.UUID.generate()
    parent = self()

    user =
      committed(fn ->
        suffix = System.unique_integer([:positive])

        {:ok, user} =
          Users.insert(%{
            email: "binding#{suffix}@example.com",
            username: "binding#{suffix}",
            password: "password123"
          })

        user
      end)

    on_exit(fn -> committed(fn -> Repo.delete!(user) end) end)

    enrollments = for _ <- 1..2, do: committed(fn -> Daemons.create(user.id) end)

    attempts =
      for {:ok, daemon, token} <- enrollments, _ <- 1..2 do
        Task.async(fn ->
          committed(fn ->
            send(parent, {:ready, self()})

            receive do
              :exchange -> Daemons.exchange_bootstrap(daemon.id, token, location_id: location)
            end
          end)
        end)
      end

    for %{pid: pid} <- attempts, do: assert_receive({:ready, ^pid}, 5000)
    Enum.each(attempts, &send(&1.pid, :exchange))
    results = Task.await_many(attempts)
    assert Enum.count(results, &match?({:ok, %{location_id: ^location}, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, :invalid_credentials}, &1)) == 3
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
