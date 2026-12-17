defmodule Sacrum.ChatCatalog.MoveTest do
  use Sacrum.DataCase, async: true
  use ExUnitProperties

  alias Sacrum.Accounts.{ChatCatalog, Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{ChatCatalogEntry, ReviewThread, StepExecution, TaskRun}

  @chats ~w(root child-a child-b grand)
  @parents %{"child-a" => "root", "child-b" => "root", "grand" => "child-a"}

  setup do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sacrum.Repo.Users.insert(%{
        email: "chat-move#{n}@example.com",
        username: "chatmove#{n}",
        password: "password123"
      })

    {:ok, source} = Projects.insert(user.id, %{name: "Source"})
    {:ok, destination} = Projects.insert(user.id, %{name: "Destination"})

    %{u: user.id, projects: {source.id, destination.id}}
  end

  property "moves, stale source writes, retries and deletes follow the reference model", c do
    projects = member_of([0, 1])
    payloads = frequency([{3, constant(:idle)}, {3, constant(:working)}, {1, constant(:deleted)}])

    commands =
      frequency([
        {2, tuple({constant(:move), projects, boolean(), boolean()})},
        {3, tuple({constant(:put), member_of(@chats), projects, boolean(), boolean(), payloads})}
      ])

    check all(sequence <- list_of(commands, min_length: 1, max_length: 25), max_runs: 80) do
      c = Map.put(c, :m, machine(c))
      model = seed_group(c)

      Enum.reduce(sequence, model, fn command, model ->
        step = resolve(command, model)
        {expected, next} = expect(step, model)

        assert run(step, c) == expected, "#{inspect(step)} from #{inspect(model)}"

        assert stored(c) ==
                 Map.new(next.rows, fn {chat, row} -> {chat, observable(row, next)} end)

        assert_reads(c, next)

        next
      end)
    end
  end

  test "a move preserves identity, grouping and content while bumping every revision once", c do
    c = Map.put(c, :m, machine(c))
    {source, destination} = c.projects
    {:ok, task} = Tasks.insert(c.u, source, %{title: "Source ticket", level: "ticket"})

    classification = %{
      "tool_id" => String.duplicate("a", 64),
      "input_hash" => String.duplicate("b", 64),
      "classifier_fingerprint" => String.duplicate("c", 64),
      "labels" => ["file edits"]
    }

    root =
      put!(c, source, "root", 0, %{
        "metadata" => %{"title" => "Root", "providerResumeId" => "native-root"},
        "classifications" => [classification]
      })

    child =
      put!(c, source, "child", 0, %{
        "parent_chat_id" => "root",
        "metadata" => %{"providerParentResumeId" => "native-root"}
      })

    grandchild = put!(c, source, "grandchild", 0, %{"parent_chat_id" => "child"})
    linked = put!(c, source, "tombstone", 0, %{"parent_chat_id" => "root", "task_id" => task.id})
    tombstone = put!(c, source, "tombstone", linked.revision, %{"deleted" => true})
    bystander = put!(c, source, "bystander", 0, %{})
    other_machine = put!(Map.put(c, :m, machine(c)), source, "root", 0, %{})
    mutation = Ecto.UUID.generate()

    assert {:ok, %{status: "accepted", entries: entries}} =
             ChatCatalog.move(c.u, c.m, "root", source, destination, root.revision, mutation)

    assert Enum.map(entries, & &1.chat_id) == ["root", "child", "tombstone", "grandchild"]

    for {before, moved} <- Enum.zip([root, child, tombstone, grandchild], entries) do
      assert moved == Repo.get!(ChatCatalogEntry, before.id)
      assert moved.project_id == destination
      assert moved.revision == before.revision + 1
      assert moved.mutation_id == mutation

      assert Map.delete(ChatCatalogEntry.payload(moved), "task_id") ==
               Map.delete(ChatCatalogEntry.payload(before), "task_id")
    end

    assert Enum.at(entries, 2).task_id == nil
    assert Repo.get!(ChatCatalogEntry, bystander.id) == bystander
    assert Repo.get!(ChatCatalogEntry, other_machine.id) == other_machine

    assert {:ok, %{status: "accepted", entries: ^entries}} =
             ChatCatalog.move(c.u, c.m, "root", source, destination, root.revision, mutation)
  end

  test "rejected moves name the blocking chats and leave every row unchanged", c do
    {source, destination} = c.projects
    {:ok, other_owner} = other_owner()
    {:ok, foreign} = Projects.insert(other_owner.id, %{name: "Foreign"})

    cases = [
      {"not a root", fn _c -> {"child-a", destination} end, :not_root},
      {"missing destination", fn _c -> {"root", Ecto.UUID.generate()} end, :not_found},
      {"foreign destination", fn _c -> {"root", foreign.id} end, :not_found},
      {"task link",
       fn c ->
         {:ok, task} = Tasks.insert(c.u, source, %{title: "Linked", level: "task"})
         put!(c, source, "child-b", 1, %{"task_id" => task.id})
         {"root", destination}
       end, {:project_links, ["child-b"]}},
      {"gate links",
       fn c ->
         %{run: run, execution: execution} = gate(c, source)
         put!(c, source, "root", 1, %{"gate_task_run_id" => run.id})
         put!(c, source, "grand", 1, %{"gate_execution_id" => execution.id})
         {"root", destination}
       end, {:project_links, ["root", "grand"]}},
      {"review threads",
       fn c ->
         thread = review_thread(c, source, "child-a")
         Repo.update!(Ecto.Changeset.change(thread, deleted: true))
         review_thread(c, source, "grand")
         {"root", destination}
       end, {:review_threads, ["child-a", "grand"]}}
    ]

    for {name, arrange, reason} <- cases do
      c = Map.put(c, :m, machine(c))
      seed_group(c)
      {chat_id, target} = arrange.(c)

      revision =
        Repo.one!(
          from e in ChatCatalogEntry,
            where: e.installation_id == ^c.m and e.chat_id == ^chat_id,
            select: e.revision
        )

      before = snapshot(c)

      assert ChatCatalog.move(c.u, c.m, chat_id, source, target, revision, Ecto.UUID.generate()) ==
               {:error, reason},
             name

      assert snapshot(c) == before, name
    end

    c = Map.put(c, :m, machine(c))
    seed_group(c)

    assert {:error, :not_found} =
             ChatCatalog.move(
               other_owner.id,
               c.m,
               "root",
               source,
               destination,
               1,
               Ecto.UUID.generate()
             )

    assert {:error, :invalid_payload} =
             ChatCatalog.move(c.u, c.m, "root", source, source, 1, Ecto.UUID.generate())
  end

  defp resolve({:move, from, retry?, stale?}, model) do
    %{op: :move, chat: "root", project: from, payload: nil}
    |> Map.merge(arguments(model.rows["root"], retry?, stale?))
  end

  defp resolve({:put, chat, project, retry?, stale?, payload}, model) do
    %{op: :put, chat: chat, project: project, payload: payload}
    |> Map.merge(arguments(model.rows[chat], retry?, stale?))
  end

  defp arguments(row, retry?, stale?) do
    %{
      mutation: if(retry?, do: row.mutation, else: Ecto.UUID.generate()),
      revision: if(stale?, do: row.revision - 1, else: row.revision)
    }
  end

  defp expect(%{op: :move} = step, model) do
    root = model.rows["root"]
    destination = 1 - step.project

    cond do
      step.mutation == root.mutation and model.project == destination ->
        {:accepted, model}

      model.project != step.project or step.revision != root.revision or root.deleted ->
        {:conflict, model}

      true ->
        rows = Map.new(model.rows, fn {chat, row} -> {chat, advance(row, step.mutation, %{})} end)
        {:accepted, %{model | project: destination, rows: rows}}
    end
  end

  defp expect(%{op: :put, chat: chat} = step, model) do
    row = model.rows[chat]

    cond do
      model.project != step.project ->
        {:conflict, model}

      step.mutation == row.mutation ->
        {:accepted, model}

      row.deleted or step.revision != row.revision ->
        {:conflict, model}

      true ->
        {:accepted,
         put_in(model.rows[chat], advance(row, step.mutation, model_change(step.payload)))}
    end
  end

  defp run(%{op: :move} = step, c) do
    source = elem(c.projects, step.project)
    destination = elem(c.projects, 1 - step.project)

    case ChatCatalog.move(c.u, c.m, "root", source, destination, step.revision, step.mutation) do
      {:ok, %{status: "accepted", entries: entries}} ->
        assert Enum.map(entries, & &1.chat_id) == @chats
        assert Enum.uniq(Enum.map(entries, & &1.project_id)) == [destination]
        :accepted

      {:ok, %{status: "conflict", entries: [%{chat_id: "root"}]}} ->
        :conflict

      error ->
        error
    end
  end

  defp run(%{op: :put} = step, c) do
    project_id = elem(c.projects, step.project)
    payload = payload(step.payload)

    case ChatCatalog.put(c.u, project_id, c.m, step.chat, step.revision, step.mutation, payload) do
      {:ok, %{status: status}} -> String.to_existing_atom(status)
      error -> error
    end
  end

  defp advance(row, mutation, changes),
    do: Map.merge(row, Map.merge(changes, %{revision: row.revision + 1, mutation: mutation}))

  defp model_change(:deleted), do: %{deleted: true}
  defp model_change(status), do: %{status: status}

  defp payload(:deleted), do: %{"deleted" => true}
  defp payload(status), do: %{"status" => Atom.to_string(status)}

  defp observable(row, model),
    do: row |> Map.take([:revision, :deleted, :status]) |> Map.put(:project, model.project)

  defp seed_group(c) do
    source = elem(c.projects, 0)

    rows =
      Map.new(@chats, fn chat ->
        payload = if parent = @parents[chat], do: %{"parent_chat_id" => parent}, else: %{}
        entry = put!(c, source, chat, 0, payload)
        {chat, %{revision: 1, deleted: false, status: :idle, mutation: entry.mutation_id}}
      end)

    %{project: 0, rows: rows}
  end

  defp stored(c) do
    projects = %{elem(c.projects, 0) => 0, elem(c.projects, 1) => 1}

    Repo.all(from e in ChatCatalogEntry, where: e.user_id == ^c.u and e.installation_id == ^c.m)
    |> Map.new(fn entry ->
      {entry.chat_id,
       %{
         project: Map.fetch!(projects, entry.project_id),
         revision: entry.revision,
         deleted: entry.deleted,
         status: entry.status
       }}
    end)
  end

  defp assert_reads(c, model) do
    live = for {chat, row} <- model.rows, not row.deleted, into: MapSet.new(), do: chat

    for project <- [0, 1] do
      project_id = elem(c.projects, project)
      {:ok, snapshot} = ChatCatalog.list(c.u, project_id, c.m, nil, 200, true)
      {:ok, history} = ChatCatalog.history(c.u, project_id, c.m, nil, 200, true)
      owned? = project == model.project

      assert Enum.map(snapshot.entries, & &1.chat_id) ==
               if(owned?, do: Enum.sort(@chats), else: [])

      assert MapSet.new(history.entries, & &1.chat_id) == if(owned?, do: live, else: MapSet.new())
    end
  end

  defp snapshot(c),
    do: Repo.all(from e in ChatCatalogEntry, where: e.user_id == ^c.u, order_by: e.id)

  defp put!(c, project_id, chat, revision, payload) do
    {:ok, %{status: "accepted", entry: entry}} =
      ChatCatalog.put(c.u, project_id, c.m, chat, revision, Ecto.UUID.generate(), payload)

    entry
  end

  defp machine(c) do
    id = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(c.u, id)
    id
  end

  defp other_owner do
    n = System.unique_integer([:positive])

    Sacrum.Repo.Users.insert(%{
      email: "chat-move-foreign#{n}@example.com",
      username: "chatmoveforeign#{n}",
      password: "password123"
    })
  end

  defp gate(c, project_id) do
    {:ok, task} = Tasks.insert(c.u, project_id, %{title: "Gate", level: "task"})

    run =
      Repo.insert!(%TaskRun{
        user_id: c.u,
        project_id: project_id,
        task_id: task.id,
        status: :completed,
        started_at: DateTime.utc_now()
      })

    execution =
      Repo.insert!(%StepExecution{
        user_id: c.u,
        project_id: project_id,
        task_id: task.id,
        task_run_id: run.id,
        step_name: "gate",
        status: "completed"
      })

    %{run: run, execution: execution}
  end

  defp review_thread(c, project_id, parent_chat_id) do
    %ReviewThread{user_id: c.u, project_id: project_id, installation_id: c.m}
    |> ReviewThread.changeset(%{
      id: Ecto.UUID.generate(),
      parent_chat_id: parent_chat_id,
      path: "lib/example.ex",
      side: "RIGHT",
      home_kind: :worktree,
      original_commit_id: String.duplicate("a", 40),
      original_blob_id: String.duplicate("b", 40),
      original_start_line: 2,
      original_line: 2,
      start_line: 2,
      line: 2
    })
    |> Repo.insert!()
  end
end
