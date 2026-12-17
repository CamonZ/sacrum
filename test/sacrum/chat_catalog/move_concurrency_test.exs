defmodule Sacrum.ChatCatalog.MoveConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts.{ChatCatalog, Projects}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{ChatCatalogEntry, User}

  test "racing moves, retries and stale source writes serialize without duplication" do
    c = committed(&fixture/0)
    {source, destination} = c.projects
    mutation = Ecto.UUID.generate()

    try do
      holder = hold_group_locks(c)

      racers = [
        move: fn -> ChatCatalog.move(c.u, c.m, "root", source, destination, 1, mutation) end,
        retry: fn -> ChatCatalog.move(c.u, c.m, "root", source, destination, 1, mutation) end,
        rival: fn ->
          ChatCatalog.move(c.u, c.m, "root", source, destination, 1, Ecto.UUID.generate())
        end,
        stale_root: fn -> put(c, source, "root", 1, %{"status" => "idle"}) end,
        child: fn -> put(c, source, "child", 1, %{"metadata" => %{"title" => "Raced"}}) end
      ]

      tasks =
        Enum.reduce(racers, [], fn {name, call}, started ->
          started = started ++ [{name, start_waiting(call)}]
          await_lock_waits(Enum.map(started, fn {_name, {_task, backend}} -> backend end))
          started
        end)

      send(holder, :release)

      results = Map.new(tasks, fn {name, {task, _pid}} -> {name, Task.await(task, 10_000)} end)
      rows = committed(fn -> Repo.all(from e in ChatCatalogEntry, where: e.user_id == ^c.u) end)
      by_chat = Map.new(rows, &{&1.chat_id, &1})

      assert length(rows) == 2
      assert Enum.all?(rows, &(&1.project_id == destination))
      assert by_chat["root"].revision == 2
      assert by_chat["root"].mutation_id == mutation

      accepted = for {name, {:ok, %{status: "accepted"}}} <- results, do: name
      conflicted = for {name, {:ok, %{status: "conflict"}}} <- results, do: name
      assert MapSet.new(results, &elem(&1, 0)) == MapSet.new(accepted ++ conflicted)
      assert :move in accepted and :retry in accepted
      assert :rival in conflicted and :stale_root in conflicted

      for name <- [:move, :retry] do
        assert {:ok, %{entries: [%{chat_id: "root", revision: 2} | _]}} = results[name]
      end

      if :child in accepted,
        do:
          assert(
            {by_chat["child"].revision, by_chat["child"].metadata} == {3, %{"title" => "Raced"}}
          ),
        else: assert({by_chat["child"].revision, by_chat["child"].metadata} == {2, %{}})
    after
      committed(fn -> Repo.delete_all(from u in User, where: u.id == ^c.u) end)
    end
  end

  defp fixture do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sacrum.Repo.Users.insert(%{
        email: "chat-move-race#{n}@example.com",
        username: "chatmoverace#{n}",
        password: "password123"
      })

    {:ok, source} = Projects.insert(user.id, %{name: "Race source"})
    {:ok, destination} = Projects.insert(user.id, %{name: "Race destination"})
    machine = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(user.id, machine)
    c = %{u: user.id, m: machine, projects: {source.id, destination.id}}

    {:ok, _} = put(c, source.id, "root", 0, %{})
    {:ok, _} = put(c, source.id, "child", 0, %{"parent_chat_id" => "root"})
    c
  end

  defp put(c, project_id, chat, revision, payload),
    do: ChatCatalog.put(c.u, project_id, c.m, chat, revision, Ecto.UUID.generate(), payload)

  defp hold_group_locks(c) do
    test = self()

    holder =
      spawn_link(fn ->
        committed(fn ->
          Repo.transaction(fn ->
            Repo.all(
              from e in ChatCatalogEntry,
                where: e.user_id == ^c.u and e.installation_id == ^c.m,
                lock: "FOR UPDATE"
            )

            send(test, :locked)

            receive do
              :release -> :ok
            end
          end)
        end)
      end)

    assert_receive :locked, 5_000
    holder
  end

  defp start_waiting(call) do
    test = self()

    task =
      Task.async(fn ->
        committed(fn ->
          send(test, {:backend, self(), Repo.query!("SELECT pg_backend_pid()").rows})
          call.()
        end)
      end)

    assert_receive {:backend, pid, [[backend]]} when pid == task.pid, 5_000
    {task, backend}
  end

  defp await_lock_waits(backends) do
    %{rows: [[waiting]]} =
      committed(fn ->
        Repo.query!(
          "SELECT count(*) FROM pg_stat_activity WHERE pid = ANY($1) AND wait_event_type = 'Lock'",
          [backends]
        )
      end)

    unless waiting == length(backends), do: await_lock_waits(backends)
  end

  defp committed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
