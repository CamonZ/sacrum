defmodule Sacrum.Repo.LocationExchangeConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Repo
  alias Sacrum.Repo.{Daemons, Users}
  alias Sacrum.Repo.Schemas.{Daemon, DaemonCredential}

  test "concurrent retries and competing enrollments commit one binding" do
    location = Ecto.UUID.generate()
    parent = self()

    user = create_user()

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

  test "competing daemons bind once while another account binds the same location" do
    location = Ecto.UUID.generate()
    [owner, foreign] = for _ <- 1..2, do: create_user()
    [first, second, other] = Enum.map([owner, owner, foreign], &create_enrollment/1)

    [first_result, second_result, other_result] =
      race([{first, location}, {second, location}, {other, location}])

    {winner, loser} =
      case {first_result, second_result} do
        {{:ok, _, _}, {:error, :invalid_credentials}} -> {first, second}
        {{:error, :invalid_credentials}, {:ok, _, _}} -> {second, first}
      end

    assert {:ok, %{location_id: ^location}, _} = other_result

    assert_bound(winner, location)
    assert_unenrolled(loser)
    assert_bound(other, location)
  end

  test "a malformed contender cannot consume the token its valid retries race for" do
    location = Ecto.UUID.generate()
    enrollment = create_enrollment(create_user())

    [malformed | retries] =
      race([{enrollment, "bad"}, {enrollment, location}, {enrollment, location}])

    assert malformed == {:error, :invalid_credentials}
    assert Enum.count(retries, &match?({:ok, %{location_id: ^location}, _}, &1)) == 1
    assert Enum.count(retries, &(&1 == {:error, :invalid_credentials})) == 1

    assert_bound(enrollment, location)
  end

  defp create_enrollment(user) do
    {:ok, daemon, token} = committed(fn -> Daemons.create(user.id) end)
    %{id: daemon.id, token: token}
  end

  defp assert_bound(enrollment, location) do
    {daemon, kinds} = durable_state(enrollment)

    assert daemon.location_id == location
    assert daemon.enrolled_at
    assert kinds == ["access", "refresh"]
  end

  defp assert_unenrolled(enrollment) do
    {daemon, kinds} = durable_state(enrollment)

    assert %{location_id: nil, enrolled_at: nil} = daemon
    assert kinds == ["bootstrap"]
  end

  defp durable_state(%{id: id}) do
    committed(fn ->
      usable_kinds =
        Repo.all(
          from c in DaemonCredential,
            where: c.daemon_id == ^id and c.status == "active" and is_nil(c.consumed_at),
            order_by: c.credential_kind,
            select: c.credential_kind
        )

      {Repo.get!(Daemon, id), usable_kinds}
    end)
  end

  # Starts every exchange while its daemon row is locked and releases the locks
  # only once PostgreSQL reports all sessions waiting on them. Every contender and
  # the lock holder needs its own connection, and the pool has only 4 on 2 cores.
  defp race(contenders) when length(contenders) <= 3 do
    parent = self()
    daemon_ids = contenders |> Enum.map(fn {enrollment, _} -> enrollment.id end) |> Enum.uniq()

    {:ok, tasks} =
      committed(fn ->
        Repo.transaction(fn ->
          Repo.all(from d in Daemon, where: d.id in ^daemon_ids, lock: "FOR UPDATE")

          tasks =
            for {enrollment, location} <- contenders do
              Task.async(fn ->
                committed(fn ->
                  %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
                  send(parent, {:backend, self(), backend})

                  Daemons.exchange_bootstrap(enrollment.id, enrollment.token,
                    location_id: location
                  )
                end)
              end)
            end

          backends =
            for %{pid: pid} <- tasks do
              assert_receive {:backend, ^pid, backend}, 5_000
              backend
            end

          await_blocked(backends, System.monotonic_time(:millisecond) + 5_000)
          tasks
        end)
      end)

    Task.await_many(tasks, 10_000)
  end

  defp await_blocked(backends, deadline) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE pid = ANY($1) AND wait_event_type = 'Lock'",
        [backends]
      )

    if count != length(backends) do
      assert System.monotonic_time(:millisecond) < deadline, "exchanges did not all contend"
      await_blocked(backends, deadline)
    end
  end

  defp create_user do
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
    user
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
