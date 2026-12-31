defmodule Sacrum.Repo.CheckoutInventoryConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts.{CheckoutInventories, Projects}
  alias Sacrum.Repo
  alias Sacrum.Repo.{Daemons, Users}
  alias Sacrum.Repo.Schemas.{CheckoutInventory, ProjectCheckout}

  setup do
    suffix = System.unique_integer([:positive])

    {user, daemon, generation, projects} =
      committed(fn ->
        {:ok, user} =
          Users.insert(%{
            email: "inventory-race#{suffix}@example.com",
            username: "inventory_race#{suffix}",
            password: "password123"
          })

        {:ok, daemon, token} = Daemons.create(user.id)

        {:ok, daemon, _} =
          Daemons.exchange_bootstrap(daemon.id, token, location_id: Ecto.UUID.generate())

        {:ok, %{generation: generation}} = CheckoutInventories.open(daemon)

        projects =
          for name <- ["First", "Second"] do
            {:ok, project} = Projects.insert(user.id, %{name: name})
            project.id
          end

        {user, daemon, generation, projects}
      end)

    on_exit(fn -> committed(fn -> Repo.delete!(user) end) end)
    %{daemon: daemon, generation: generation, projects: projects}
  end

  test "contending snapshots and a retry commit as if serial", ctx do
    [first, second] = ctx.projects
    complete = payload(ctx.generation, 1, true, [first])
    partial = payload(ctx.generation, 2, false, [second])

    [complete_result, partial_result, retry_result] =
      race(ctx.daemon, [
        fn -> CheckoutInventories.report(ctx.daemon, complete) end,
        fn -> CheckoutInventories.report(ctx.daemon, partial) end,
        fn -> CheckoutInventories.report(ctx.daemon, partial) end
      ])

    expected =
      case complete_result do
        {:ok, _} -> Enum.sort([first, second])
        {:error, :stale} -> [second]
      end

    assert {:ok, %{sequence: 2, project_ids: ^expected}} = partial_result
    assert retry_result == partial_result
    assert discovered(ctx.daemon) == expected
  end

  test "a snapshot racing a reconnect cannot advance the new generation", ctx do
    snapshot = payload(ctx.generation, 1, true, ctx.projects)

    [report, {:ok, reopened}] =
      race(ctx.daemon, [
        fn -> CheckoutInventories.report(ctx.daemon, snapshot) end,
        fn -> CheckoutInventories.open(ctx.daemon) end
      ])

    expected = if match?({:ok, _}, report), do: Enum.sort(ctx.projects), else: []
    assert discovered(ctx.daemon) == expected

    committed(fn ->
      assert %{sequence: 0, generation: generation} =
               Repo.get_by!(CheckoutInventory, location_id: ctx.daemon.location_id)

      assert generation == reopened.generation
      assert CheckoutInventories.report(ctx.daemon, snapshot) == {:error, :stale}
    end)
  end

  defp payload(generation, sequence, complete, projects) do
    %{
      "version" => 1,
      "generation" => generation,
      "sequence" => sequence,
      "complete" => complete,
      "checkouts" => Enum.map(projects, &%{"project_id" => &1})
    }
  end

  defp discovered(daemon) do
    committed(fn ->
      Repo.all(
        from c in ProjectCheckout,
          where: c.location_id == ^daemon.location_id,
          order_by: c.project_id,
          select: c.project_id
      )
    end)
  end

  # Holds the inventory row until PostgreSQL reports every contender waiting on it.
  defp race(daemon, contenders) do
    parent = self()

    {:ok, tasks} =
      committed(fn ->
        Repo.transaction(fn ->
          Repo.one!(
            from i in CheckoutInventory,
              where: i.location_id == ^daemon.location_id,
              lock: "FOR UPDATE"
          )

          tasks = Enum.map(contenders, &contend(&1, parent))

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

  defp contend(fun, parent) do
    Task.async(fn ->
      committed(fn ->
        %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
        send(parent, {:backend, self(), backend})
        fun.()
      end)
    end)
  end

  defp await_blocked(backends, deadline) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE pid = ANY($1) AND wait_event_type = 'Lock'",
        [backends]
      )

    if count != length(backends) do
      assert System.monotonic_time(:millisecond) < deadline, "snapshots did not all contend"
      await_blocked(backends, deadline)
    end
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
