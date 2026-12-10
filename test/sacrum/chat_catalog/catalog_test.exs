defmodule Sacrum.ChatCatalog.CatalogTest do
  use Sacrum.DataCase, async: true
  alias Sacrum.Accounts.{ChatCatalog, Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.{ChatCatalogEntry, ReviewThread, TaskRun, StepExecution}

  setup do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sacrum.Repo.Users.insert(%{
        email: "chat#{n}@example.com",
        username: "chat#{n}",
        password: "password123"
      })

    {:ok, project} = Projects.insert(user.id, %{name: "Catalog"})
    {:ok, project2} = Projects.insert(user.id, %{name: "Other"})
    machine = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(user.id, machine)
    %{u: user.id, p: project.id, p2: project2.id, m: machine}
  end

  defp put(c, chat, rev, payload, mutation \\ Ecto.UUID.generate()),
    do: ChatCatalog.put(c.u, c.p, c.m, chat, rev, mutation, payload)

  test "discussions require a known kind, thread UUID and parent while missing kind remains compatible",
       c do
    {:ok, _} = put(c, "parent", 0, %{})
    thread = create_review_thread(c, "parent")
    discussion = discussion_payload(thread)

    for payload <- [
          Map.delete(discussion, "review_thread_id"),
          Map.delete(discussion, "parent_chat_id"),
          Map.delete(discussion, "metadata"),
          %{discussion | "review_thread_id" => nil},
          %{discussion | "parent_chat_id" => nil},
          %{discussion | "parent_chat_id" => " "},
          %{discussion | "metadata" => %{"kind" => "chat"}},
          %{"review_thread_id" => thread.id}
        ] do
      assert {:error, changeset} = put(c, "invalid", 0, payload)
      assert errors_on(changeset).metadata == ["kind and discussion links are inconsistent"]
    end

    for payload <- [
          %{discussion | "review_thread_id" => "invalid-uuid"},
          %{"metadata" => %{"kind" => nil}},
          %{"metadata" => %{"kind" => "unknown"}}
        ] do
      assert {:error, :invalid_payload} = put(c, "invalid", 0, payload)
    end

    for metadata <- [%{"title" => "Existing chat"}, %{"kind" => "chat"}] do
      {:ok, %{entry: chat}} =
        put(c, Ecto.UUID.generate(), 0, %{
          "metadata" => metadata,
          "parent_chat_id" => "parent"
        })

      assert %{"metadata" => ^metadata, "review_thread_id" => nil, "parent_chat_id" => "parent"} =
               ChatCatalogEntry.payload(Repo.get!(ChatCatalogEntry, chat.id))
    end
  end

  test "discussion links roundtrip and survive unrelated partial updates", c do
    {:ok, _} = put(c, "parent", 0, %{})
    thread = create_review_thread(c, "parent")
    discussion = discussion_payload(thread)

    assert {:ok, %{entry: created}} = put(c, "discussion", 0, discussion)

    assert {:ok, %{entry: working}} =
             put(c, "discussion", created.revision, %{"status" => "working"})

    metadata = %{
      "kind" => "discussion",
      "title" => "New title",
      "providerResumeId" => "new-transcript"
    }

    assert {:ok, %{entry: updated}} =
             put(c, "discussion", working.revision, %{"metadata" => metadata})

    for patch <- [
          %{"parent_chat_id" => nil},
          %{"review_thread_id" => nil},
          %{"metadata" => %{"title" => "Missing kind"}}
        ] do
      assert {:error, changeset} = put(c, "discussion", updated.revision, patch)
      assert errors_on(changeset).metadata == ["kind and discussion links are inconsistent"]
    end

    assert Repo.get!(ChatCatalogEntry, created.id) == updated
    assert working.revision == created.revision + 1

    assert Map.take(ChatCatalogEntry.payload(updated), Map.keys(discussion)) ==
             %{discussion | "metadata" => metadata}
  end

  test "each review thread can have only one catalog discussion", c do
    {:ok, _} = put(c, "parent", 0, %{})
    thread = create_review_thread(c, "parent")
    discussion = discussion_payload(thread)

    assert {:ok, %{entry: first}} = put(c, "discussion", 0, discussion)
    assert {:error, changeset} = put(c, "duplicate", 0, discussion)
    assert errors_on(changeset).review_thread_id == ["has already been taken"]

    assert {:ok, %{entries: [%{chat_id: "discussion", id: id}, %{chat_id: "parent"}]}} =
             ChatCatalog.list(c.u, c.p, c.m)

    assert id == first.id
  end

  test "discussion foreign key matches the parent and full scope", c do
    {:ok, _} = put(c, "parent", 0, %{})
    {:ok, _} = put(c, "other-parent", 0, %{})
    thread = create_review_thread(c, "parent")
    discussion = discussion_payload(thread)

    assert {:error, changeset} =
             put(c, "discussion", 0, %{discussion | "parent_chat_id" => "other-parent"})

    assert errors_on(changeset).review_thread_id == ["does not exist"]

    other_machine = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(c.u, other_machine)

    n = System.unique_integer([:positive])

    {:ok, other_owner} =
      Sacrum.Repo.Users.insert(%{
        email: "foreign-discussion#{n}@example.com",
        username: "foreigndiscussion#{n}",
        password: "password123"
      })

    {:ok, other_project} = Projects.insert(other_owner.id, %{name: "Foreign catalog"})
    {:ok, _} = ChatCatalog.register(other_owner.id, c.m)

    for {scope, parent} <- [
          {%{c | p: c.p2}, "parent-in-other-project"},
          {%{c | m: other_machine}, "parent"},
          {%{c | u: other_owner.id, p: other_project.id}, "parent"}
        ] do
      {:ok, _} = put(scope, parent, 0, %{})

      assert {:error, changeset} =
               put(scope, "discussion", 0, %{discussion | "parent_chat_id" => parent})

      assert errors_on(changeset).review_thread_id == ["does not exist"]

      assert {:ok, %{entries: [%{chat_id: ^parent}]}} =
               ChatCatalog.list(scope.u, scope.p, scope.m)
    end

    assert {:ok, %{entries: entries}} = ChatCatalog.list(c.u, c.p, c.m)
    assert Enum.map(entries, & &1.chat_id) == ["other-parent", "parent"]
  end

  test "parent tombstones leave other parents and catalog scopes live", c do
    other_machine = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(c.u, other_machine)
    suffix = System.unique_integer([:positive])

    {:ok, other_owner} =
      Sacrum.Repo.Users.insert(%{
        email: "cascade-owner-#{suffix}@example.com",
        username: "cascadeowner#{suffix}",
        password: "password123"
      })

    {:ok, foreign_project} = Projects.insert(other_owner.id, %{name: "Foreign catalog"})
    {:ok, _} = ChatCatalog.register(other_owner.id, c.m)
    {:ok, _} = put(c, "parent", 0, %{})

    survivors =
      for {scope, parent} <- [
            {c, "other-parent"},
            {%{c | p: c.p2}, "other-project-parent"},
            {%{c | m: other_machine}, "parent"},
            {%{c | u: other_owner.id, p: foreign_project.id}, "parent"}
          ] do
        {:ok, _} = put(scope, parent, 0, %{})
        thread = create_review_thread(scope, parent)

        {:ok, %{entry: discussion}} =
          put(scope, "discussion-#{parent}", 0, discussion_payload(thread))

        {thread, discussion}
      end

    assert {:ok, %{status: "accepted"}} = put(c, "parent", 1, %{"deleted" => true})

    for {thread, discussion} <- survivors do
      assert Repo.get_by!(ReviewThread,
               id: thread.id,
               user_id: thread.user_id,
               project_id: thread.project_id,
               installation_id: thread.installation_id
             ) == thread

      assert Repo.get!(ChatCatalogEntry, discussion.id) == discussion
    end
  end

  defp create_review_thread(c, parent_chat_id) do
    %ReviewThread{user_id: c.u, project_id: c.p, installation_id: c.m}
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

  defp discussion_payload(thread) do
    %{
      "metadata" => %{"kind" => "discussion"},
      "parent_chat_id" => thread.parent_chat_id,
      "review_thread_id" => thread.id
    }
  end

  test "activity status roundtrips independently of open/closed metadata and rejects invalid values",
       c do
    {:ok, %{entry: first}} = put(c, "activity", 0, %{"metadata" => %{"status" => "open"}})
    assert first.status == :idle

    Enum.reduce(1..40, first, fn n, previous ->
      status = if rem(n, 2) == 0, do: "idle", else: "working"
      {:ok, %{entry: entry}} = put(c, "activity", previous.revision, %{"status" => status})
      assert ChatCatalogEntry.payload(Repo.get!(ChatCatalogEntry, entry.id))["status"] == status
      assert entry.metadata["status"] == "open"
      assert entry.revision == previous.revision + 1
      entry
    end)

    for invalid <- [nil, true, "busy", "open", []] do
      assert {:error, :invalid_payload} =
               put(c, "invalid-status", 0, %{"status" => invalid})
    end

    {:ok, id} = Ecto.UUID.dump(first.id)

    assert_raise Postgrex.Error, fn ->
      Repo.transaction(
        fn -> Repo.query!("UPDATE chat_catalog_entries SET status='busy' WHERE id=$1", [id]) end,
        mode: :savepoint
      )
    end
  end

  test "seeded generated owner/project/machine combinations obey independent set oracle and stable pagination",
       c do
    :rand.seed(:exsss, {297, 44, 8})

    machines =
      for _ <- 1..3 do
        id = Ecto.UUID.generate()
        {:ok, _} = ChatCatalog.register(c.u, id)
        id
      end

    expected =
      for n <- 1..90 do
        m = Enum.at(machines, :rand.uniform(3) - 1)
        p = Enum.at([c.p, c.p2], :rand.uniform(2) - 1)
        id = "chat-#{n}"

        {:ok, %{status: "accepted", entry: row}} =
          put(%{c | p: p, m: m}, id, 0, %{
            "metadata" => %{"title" => id, "createdAt" => "2026-01-01T00:00:00Z"}
          })

        Repo.update_all(from(e in ChatCatalogEntry, where: e.id == ^row.id),
          set: [inserted_at: ~U[2026-01-01 00:00:00.000000Z]]
        )

        {m, p, id}
      end

    for m <- machines, p <- [c.p, c.p2] do
      oracle =
        expected
        |> Enum.filter(fn {machine, project, _} -> machine == m and project == p end)
        |> Enum.map(&elem(&1, 2))
        |> Enum.sort()

      assert page_all(c.u, p, m, nil, []) == oracle
    end

    assert {:ok, %{entries: []}} = ChatCatalog.list(c.u, c.p, Ecto.UUID.generate())

    assert {:ok, %{entries: []}} =
             ChatCatalog.list(Ecto.UUID.generate(), c.p, c.m)
  end

  defp page_all(u, p, m, cursor, acc, include_completed \\ false, page_size \\ 3) do
    {:ok, page} = ChatCatalog.list(u, p, m, cursor, page_size, include_completed)
    next = acc ++ Enum.map(page.entries, & &1.chat_id)

    if page.next_cursor do
      assert next != acc
      assert page.next_cursor != cursor
      page_all(u, p, m, page.next_cursor, next, include_completed, page_size)
    else
      next
    end
  end

  test "completed-task filtering precedes pagination and opt-in returns the whole catalog", c do
    cases =
      for n <- 0..11 do
        id = String.pad_leading(Integer.to_string(n), 2, "0")
        linked? = rem(n, 4) != 0
        completed? = linked? and rem(n, 3) != 0

        task_id =
          if linked? do
            level = Enum.at(["epic", "ticket", "task"], rem(n, 3))
            {:ok, task} = Tasks.insert(c.u, c.p, %{title: id, level: level})

            Repo.update!(
              Ecto.Changeset.change(task,
                completed_at: if(completed?, do: DateTime.utc_now()),
                archived: rem(n, 5) == 0
              )
            )

            task.id
          end

        # Exercise inserts and updates for each supported harness.
        harness = Enum.at(~w(acp codex claude), div(n, 2) |> rem(3))

        revision =
          if rem(n, 2) == 1 do
            {:ok, %{entry: entry}} = put(c, id, 0, %{})
            entry.revision
          else
            0
          end

        {:ok, %{entry: entry}} =
          put(c, id, revision, %{
            "task_id" => task_id,
            "metadata" => %{"harness" => harness}
          })

        assert entry.task_id == task_id
        assert entry.metadata["harness"] == harness
        {id, completed?}
      end

    for include_completed <- [false, true], page_size <- [1, 2, 3, 9, 12, 20] do
      expected = for {id, completed?} <- cases, include_completed or not completed?, do: id
      assert page_all(c.u, c.p, c.m, nil, [], include_completed, page_size) == expected
    end

    assert length(Sacrum.Repo.ChatCatalog.list(c.u, c.p, c.m, nil, 100)) ==
             Enum.count(cases, fn {_, completed?} -> not completed? end)

    assert length(Sacrum.Repo.ChatCatalog.list(c.u, c.p, c.m, nil, 100, true)) == 12

    assert {:error, "include_completed must be a boolean"} =
             ChatCatalog.list(c.u, c.p, c.m, nil, 100, nil)

    # Task completion is reversible; no catalog mutation is required to reveal it again.
    Repo.update_all(from(t in Sacrum.Repo.Schemas.Task, where: t.project_id == ^c.p),
      set: [completed_at: nil]
    )

    assert page_all(c.u, c.p, c.m, nil, []) == Enum.map(cases, &elem(&1, 0))
  end

  test "generated existing owner/project combinations follow independent ownership oracle", c do
    owners =
      for n <- 1..3 do
        suffix = System.unique_integer([:positive])

        {:ok, user} =
          Sacrum.Repo.Users.insert(%{
            email: "owner#{suffix}@example.com",
            username: "owner#{suffix}",
            password: "password123"
          })

        projects =
          for index <- 1..2 do
            {:ok, project} = Projects.insert(user.id, %{name: "#{n}-#{index}"})
            project.id
          end

        {user.id, projects}
      end

    machines = for _ <- 1..2, do: Ecto.UUID.generate()

    all_projects =
      Enum.flat_map(owners, fn {owner, projects} -> Enum.map(projects, &{owner, &1}) end)

    for {user, _} <- owners, machine <- machines do
      {:ok, _} = ChatCatalog.register(user, machine)

      for {owner, project} <- all_projects do
        result = put(%{c | u: user, p: project, m: machine}, project, 0, %{})

        if owner == user do
          assert {:ok,
                  %{entry: %{user_id: ^user, project_id: ^project, installation_id: ^machine}}} =
                   result

          assert {:ok, %{entries: [%{chat_id: ^project}]}} =
                   ChatCatalog.list(user, project, machine)
        else
          assert {:error, %Ecto.Changeset{}} = result

          assert {:ok, %{entries: [], next_cursor: nil}} =
                   ChatCatalog.list(user, project, machine)
        end
      end
    end
  end

  test "reference CAS model survives generated stale/repeated writes and terminal tombstones",
       c do
    :rand.seed(:exsss, {8, 44, 297})
    events = for n <- 1..100, do: {n, if(n == 75, do: 3, else: :rand.uniform(5))}

    Enum.reduce(events, %{revision: 0, deleted: false, mutation: nil, title: nil}, fn {n, choice},
                                                                                      model ->
      revision = if choice == 1, do: max(0, model.revision - 1), else: model.revision
      mutation = if choice == 2 and model.mutation, do: model.mutation, else: Ecto.UUID.generate()
      deleted = n == 75
      title = "version-#{n}"
      accepted = model.mutation == mutation or (not model.deleted and revision == model.revision)

      {:ok, result} =
        put(
          c,
          "model",
          revision,
          %{"metadata" => %{"title" => title}, "deleted" => deleted},
          mutation
        )

      assert result.status == if(accepted, do: "accepted", else: "conflict")

      next =
        if accepted and model.mutation != mutation,
          do: %{revision: model.revision + 1, deleted: deleted, mutation: mutation, title: title},
          else: model

      assert result.entry.revision == next.revision
      assert result.entry.deleted == next.deleted
      assert result.entry.metadata["title"] == next.title
      persisted = Repo.get!(ChatCatalogEntry, result.entry.id)

      assert {persisted.revision, persisted.deleted, persisted.metadata["title"]} ==
               {next.revision, next.deleted, next.title}

      next
    end)
  end

  test "classifications including empty decisions roundtrip exactly and reject nested local fields",
       c do
    for n <- 0..50 do
      labels = if rem(n, 2) == 0, do: [], else: ["custom category #{n}", "自由なラベル", "file edits"]
      hash = :crypto.hash(:sha256, "#{n}") |> Base.encode16(case: :lower)

      classifications = [
        %{
          "tool_id" => hash,
          "input_hash" => hash,
          "classifier_fingerprint" => hash,
          "labels" => labels
        }
      ]

      payload = %{"metadata" => %{}, "classifications" => classifications}

      {:ok, %{entry: entry}} =
        put(c, "class-#{n}", 0, payload |> Jason.encode!() |> Jason.decode!())

      assert Repo.get!(ChatCatalogEntry, entry.id).classifications == classifications

      for key <- [
            "patch",
            "worktreePath",
            "gitFiles",
            "command",
            "input",
            "result",
            "association"
          ] do
        assert {:error, :invalid_payload} =
                 put(c, "bad", 0, Map.put(payload, key, "SECRET"))

        assert {:error, :invalid_payload} =
                 put(c, "bad", 0, Map.put(payload, "metadata", %{key => "SECRET"}))

        assert {:error, :invalid_payload} =
                 put(
                   c,
                   "bad",
                   0,
                   Map.put(payload, "classifications", [
                     Map.put(hd(classifications), key, "SECRET")
                   ])
                 )
      end
    end
  end

  test "database constraints guard task/gate/parent scope through direct repo paths", c do
    for level <- ["epic", "ticket", "task"] do
      {:ok, task} = Tasks.insert(c.u, c.p, %{title: level, level: level})
      assert {:ok, %{entry: entry}} = put(c, level, 0, %{"task_id" => task.id})
      assert entry.task_id == task.id
    end

    {:ok, foreign} = Tasks.insert(c.u, c.p2, %{title: "Foreign", level: "task"})

    for id <- [foreign.id, Ecto.UUID.generate()] do
      assert {:error, changeset} = put(c, "invalid", 0, %{"task_id" => id})
      assert errors_on(changeset).task_id == ["does not exist"]
    end

    {:ok, %{entry: row}} = put(c, "direct", 0, %{})

    assert_raise Ecto.ConstraintError, fn ->
      Repo.transaction(fn -> Repo.update!(Ecto.Changeset.change(row, task_id: foreign.id)) end,
        mode: :savepoint
      )
    end

    assert {:error, changeset} = put(c, "missing-parent", 0, %{"parent_chat_id" => "absent"})
    assert errors_on(changeset).parent_chat_id == ["does not exist"]
    {:ok, _} = put(%{c | p: c.p2}, "foreign-parent", 0, %{})
    assert {:error, _} = put(c, "child", 0, %{"parent_chat_id" => "foreign-parent"})
    {:ok, _} = put(c, "parent", 0, %{})
    assert {:ok, _} = put(c, "child", 0, %{"parent_chat_id" => "parent"})

    for field <- ["gate_execution_id", "gate_task_run_id"] do
      assert {:error, changeset} = put(c, "gate", 0, %{field => Ecto.UUID.generate()})

      assert Map.fetch!(errors_on(changeset), String.to_existing_atom(field)) == [
               "does not exist"
             ]
    end

    {:ok, foreign_task} = Tasks.insert(c.u, c.p2, %{title: "Gate", level: "task"})

    run =
      Repo.insert!(%TaskRun{
        user_id: c.u,
        project_id: c.p2,
        task_id: foreign_task.id,
        status: :completed,
        started_at: DateTime.utc_now()
      })

    execution =
      Repo.insert!(%StepExecution{
        user_id: c.u,
        project_id: c.p2,
        task_id: foreign_task.id,
        task_run_id: run.id,
        step_name: "gate",
        status: "completed"
      })

    assert {:error, _} = put(c, "gate-run", 0, %{"gate_task_run_id" => run.id})
    assert {:error, _} = put(c, "gate-exec", 0, %{"gate_execution_id" => execution.id})

    assert {:ok, _} =
             put(%{c | p: c.p2}, "gate-valid", 0, %{
               "gate_task_run_id" => run.id,
               "gate_execution_id" => execution.id
             })
  end

  test "raw SQL rejects missing and foreign scoped links and task deletion clears the reference",
       c do
    {:ok, task} = Tasks.insert(c.u, c.p, %{title: "Linked", level: "ticket"})
    {:ok, foreign} = Tasks.insert(c.u, c.p2, %{title: "Foreign", level: "ticket"})
    {:ok, %{entry: row}} = put(c, "raw-sql", 0, %{"task_id" => task.id})
    {:ok, row_id} = Ecto.UUID.dump(row.id)
    n = System.unique_integer([:positive])

    {:ok, other_user} =
      Sacrum.Repo.Users.insert(%{
        email: "foreign-chat#{n}@example.com",
        username: "foreignchat#{n}",
        password: "password123"
      })

    {:ok, _} = ChatCatalog.register(other_user.id, c.m)
    {:ok, foreign_owner} = Ecto.UUID.dump(other_user.id)

    assert_raise Postgrex.Error, fn ->
      Repo.transaction(
        fn ->
          Repo.query!("UPDATE chat_catalog_entries SET user_id=$1 WHERE id=$2", [
            foreign_owner,
            row_id
          ])
        end,
        mode: :savepoint
      )
    end

    machine2 = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(c.u, machine2)
    {:ok, _} = put(%{c | m: machine2}, "other-machine-parent", 0, %{})

    assert {:error, _} =
             put(c, "child-other-machine", 0, %{"parent_chat_id" => "other-machine-parent"})

    for column <- ["task_id", "gate_execution_id", "gate_task_run_id"],
        id <- [foreign.id, Ecto.UUID.generate()] do
      {:ok, binary} = Ecto.UUID.dump(id)

      assert_raise Postgrex.Error, fn ->
        Repo.transaction(
          fn ->
            Repo.query!("UPDATE chat_catalog_entries SET #{column}=$1 WHERE id=$2", [
              binary,
              row_id
            ])
          end,
          mode: :savepoint
        )
      end
    end

    for column <- ["project_id", "user_id", "installation_id"] do
      {:ok, invalid} = Ecto.UUID.dump(Ecto.UUID.generate())

      assert_raise Postgrex.Error, fn ->
        Repo.transaction(
          fn ->
            Repo.query!("UPDATE chat_catalog_entries SET #{column}=$1 WHERE id=$2", [
              invalid,
              row_id
            ])
          end,
          mode: :savepoint
        )
      end
    end

    assert_raise Postgrex.Error, fn ->
      Repo.transaction(
        fn ->
          Repo.query!("UPDATE chat_catalog_entries SET parent_chat_id='missing' WHERE id=$1", [
            row_id
          ])
        end,
        mode: :savepoint
      )
    end

    assert_raise Ecto.ConstraintError, fn ->
      Repo.transaction(
        fn ->
          Repo.insert!(%ChatCatalogEntry{
            user_id: c.u,
            project_id: c.p,
            installation_id: c.m,
            chat_id: "raw-insert",
            task_id: foreign.id,
            mutation_id: Ecto.UUID.generate()
          })
        end,
        mode: :savepoint
      )
    end

    assert {:ok, _} = Repo.delete(task)
    cleared = Repo.get!(ChatCatalogEntry, row.id)
    assert cleared.task_id == nil
    assert cleared.revision > row.revision
    assert {cleared.user_id, cleared.project_id, cleared.installation_id} == {c.u, c.p, c.m}

    assert {:ok, %{status: "conflict", entry: %{task_id: nil}}} =
             put(c, "raw-sql", row.revision, %{"task_id" => task.id})

    assert {:ok, _} = Projects.delete(Sacrum.Repo.get!(Sacrum.Repo.Schemas.Project, c.p))
    assert Repo.get(ChatCatalogEntry, row.id) == nil
  end

  test "normal association writes advance the revision exactly once", c do
    {:ok, task} = Tasks.insert(c.u, c.p, %{title: "Associate"})
    {:ok, %{entry: first}} = put(c, "revision", 0, %{})
    {:ok, %{entry: linked}} = put(c, "revision", first.revision, %{"task_id" => task.id})
    assert linked.revision == first.revision + 1
    {:ok, %{entry: cleared}} = put(c, "revision", linked.revision, %{"task_id" => nil})
    assert cleared.revision == linked.revision + 1
  end

  test "deleting individual gate history clears only its own reference", c do
    history = task_history(c, "task")

    {:ok, %{entry: entry}} =
      put(c, "gate-cleanup", 0, %{
        "task_id" => history.task.id,
        "gate_execution_id" => history.execution.id,
        "gate_task_run_id" => history.run.id
      })

    Repo.delete!(history.run)
    after_run = Repo.get!(ChatCatalogEntry, entry.id)
    assert after_run.gate_task_run_id == nil
    assert after_run.task_id == history.task.id
    assert after_run.gate_execution_id == history.execution.id
    assert after_run.revision == entry.revision + 1
    assert DateTime.compare(after_run.updated_at, entry.updated_at) == :gt

    Repo.delete!(Repo.get!(StepExecution, history.execution.id))
    after_execution = Repo.get!(ChatCatalogEntry, entry.id)
    assert after_execution.gate_execution_id == nil
    assert after_execution.task_id == history.task.id
    assert after_execution.revision == after_run.revision + 1
  end

  test "generated task deletions clear only links to deleted records and preserve chat contents",
       c do
    for level <- ["epic", "ticket", "task"], path <- [:sql, :repo], mask <- 0..7 do
      victim = task_history(c, level)
      survivor = task_history(c, "task")

      # Each bit independently chooses a reference to the deleted task's
      # history or to surviving history in the same owner/project scope.
      targets =
        for {field, bit, source} <- [
              {"task_id", 1, :task},
              {"gate_execution_id", 2, :execution},
              {"gate_task_run_id", 4, :run}
            ],
            into: %{} do
          history = if Bitwise.band(mask, bit) == 0, do: survivor, else: victim
          {field, Map.fetch!(history, source).id}
        end

      content = %{"metadata" => %{"title" => "Preserve this chat"}, "classifications" => []}

      {:ok, %{entry: entry}} =
        put(c, "delete-#{level}-#{path}-#{mask}", 0, Map.merge(content, targets))

      case path do
        :sql ->
          {:ok, id} = Ecto.UUID.dump(victim.task.id)
          Repo.query!("DELETE FROM tasks WHERE id = $1", [id])

        :repo ->
          assert {:ok, _} = Sacrum.Repo.Tasks.delete(victim.task)
      end

      refreshed = Repo.get!(ChatCatalogEntry, entry.id)

      for {field, bit} <- [{:task_id, 1}, {:gate_execution_id, 2}, {:gate_task_run_id, 4}] do
        expected = if Bitwise.band(mask, bit) == 0, do: Map.fetch!(targets, Atom.to_string(field))
        assert Map.fetch!(refreshed, field) == expected
      end

      assert refreshed.metadata == entry.metadata
      assert refreshed.classifications == entry.classifications

      assert {refreshed.user_id, refreshed.project_id, refreshed.installation_id} ==
               {c.u, c.p, c.m}

      refute refreshed.deleted

      if mask == 0,
        do: assert(refreshed.revision == entry.revision),
        else: assert(refreshed.revision > entry.revision)
    end
  end

  defp task_history(c, level) do
    {:ok, task} = Tasks.insert(c.u, c.p, %{title: "History owner", level: level})

    run =
      Repo.insert!(%TaskRun{
        user_id: c.u,
        project_id: c.p,
        task_id: task.id,
        status: :completed,
        started_at: DateTime.utc_now()
      })

    execution =
      Repo.insert!(%StepExecution{
        user_id: c.u,
        project_id: c.p,
        task_id: task.id,
        task_run_id: run.id,
        step_name: "gate",
        status: "completed"
      })

    %{task: task, run: run, execution: execution}
  end

  test "catalog writes do not select tasks and installation registration is idempotent", c do
    {:ok, task} = Tasks.insert(c.u, c.p, %{title: "No preflight", level: "task"})
    pid = self()
    handler = "catalog-#{Ecto.UUID.generate()}"

    :telemetry.attach(
      handler,
      [:sacrum, :repo, :query],
      fn _, _, metadata, _ -> if self() == pid, do: send(pid, {:query, metadata.query}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    assert {:ok, _} = put(c, "no-preflight", 0, %{"task_id" => task.id})
    queries = drain([])
    refute Enum.any?(queries, &Regex.match?(~r/SELECT.*FROM "tasks"/s, &1))

    assert {:ok, %{entries: [], next_cursor: nil}} =
             ChatCatalog.list(c.u, Ecto.UUID.generate(), c.m)

    queries = drain([])
    assert length(queries) == 1
    assert hd(queries) =~ ~s(FROM "chat_catalog_entries")
    refute Enum.any?(queries, &Regex.match?(~r/FROM "(?:projects|tasks)"/, &1))

    assert {:ok, %{user_id: owner}} = ChatCatalog.register(c.u, c.m)
    assert owner == c.u
  end

  test "linked GitHub PR metadata validates bounds, persists verbatim and rejects invalid values",
       c do
    valid_cases = [
      {"pr-full",
       %{
         "title" => "PR linked",
         "pr_host" => "github.com",
         "pr_owner" => "CamonZ",
         "pr_repo" => "sacrum",
         "pr_number" => 42
       }},
      {"pr-nulls",
       %{
         "pr_host" => nil,
         "pr_owner" => nil,
         "pr_repo" => nil,
         "pr_number" => nil
       }},
      {"pr-bounds",
       %{
         "pr_host" => String.duplicate("h", 255),
         "pr_owner" => String.duplicate("o", 100),
         "pr_repo" => String.duplicate("r", 100),
         "pr_number" => 1
       }}
    ]

    for {chat_id, metadata} <- valid_cases do
      assert {:ok, %{status: "accepted", entry: entry}} =
               put(c, chat_id, 0, %{"metadata" => metadata}),
             "expected valid PR metadata to be accepted: #{inspect(metadata)}"

      assert entry.metadata == metadata

      assert ChatCatalogEntry.payload(Repo.get!(ChatCatalogEntry, entry.id))["metadata"] ==
               metadata
    end

    {:ok, %{entries: listed}} = ChatCatalog.list(c.u, c.p, c.m)
    {:ok, %{entries: history}} = ChatCatalog.history(c.u, c.p, c.m, nil, 100, false)
    expected_by_id = Map.new(valid_cases)

    assert Map.new(listed, &{&1.chat_id, &1.metadata}) == expected_by_id
    assert Map.new(history, &{&1.chat_id, &1.metadata}) == expected_by_id

    invalid_metadata =
      Enum.map([0, -1, -999, 1.0, 1.5, "1", true, false, [], %{}], &%{"pr_number" => &1}) ++
        Enum.map(
          [String.duplicate("h", 256), String.duplicate("é", 128), 123, 1.5, true, [], %{}],
          &%{"pr_host" => &1}
        ) ++
        for(
          key <- ["pr_owner", "pr_repo"],
          bad <- [String.duplicate("a", 101), String.duplicate("é", 51), 123, 1.5, true, [], %{}],
          do: %{key => bad}
        ) ++
        [
          %{"prHost" => "github.com"},
          %{"prOwner" => "CamonZ"},
          %{"prRepo" => "sacrum"},
          %{"prNumber" => 42}
        ]

    for metadata <- invalid_metadata do
      assert {:error, :invalid_payload} == put(c, "pr-invalid", 0, %{"metadata" => metadata}),
             "expected :invalid_payload for #{inspect(metadata)}"
    end

    assert {:ok, %{entries: after_invalid}} = ChatCatalog.list(c.u, c.p, c.m)
    assert Map.new(after_invalid, &{&1.chat_id, &1.metadata}) == expected_by_id
  end

  # Regression: Vertebrae sends camelCase modes in the same mutation as task_id, so a
  # rejected mode left finished-ticket chats unlinked and visible in active history.
  test "permission modes follow the wire oracle and accepted modes persist completed task links",
       c do
    {:ok, task} = Tasks.insert(c.u, c.p, %{title: "Done", level: "ticket"})
    Repo.update!(Ecto.Changeset.change(task, completed_at: DateTime.utc_now()))

    # Independent oracle: the modes Vertebrae emits plus legacy snake_case writers.
    accepted =
      ~w(acceptEdits bypassPermissions dontAsk accept_edits bypass_permissions dont_ask auto default plan)

    # Near misses generated from every accepted value, plus unknown and non-string modes.
    near_misses =
      for mode <- accepted,
          variant <- [
            String.upcase(mode),
            String.capitalize(mode),
            String.replace(mode, "_", "-"),
            String.downcase(mode),
            mode <> " "
          ],
          variant not in accepted,
          uniq: true,
          do: variant

    rejected = near_misses ++ ["", "yolo", "bypass", 1, true, [], %{}]
    history = fn include -> ChatCatalog.history(c.u, c.p, c.m, nil, 200, include) end

    for {mode, n} <- Enum.with_index([nil | accepted] ++ rejected) do
      chat = "mode-#{n}"
      # The desktop row exists before the update that carries the ticket link.
      {:ok, %{entry: unlinked}} = put(c, chat, 0, %{"metadata" => %{"title" => chat}})
      mutation = Ecto.UUID.generate()
      update = %{"task_id" => task.id, "metadata" => %{"permissionMode" => mode}}

      if mode == nil or mode in accepted do
        assert {:ok, %{status: "accepted", entry: entry}} =
                 put(c, chat, unlinked.revision, update, mutation),
               "expected #{inspect(mode)} to be accepted"

        assert entry.task_id == task.id
        assert Repo.get!(ChatCatalogEntry, entry.id).task_id == task.id
        assert entry.metadata["permissionMode"] == mode

        {:ok, %{entries: active}} = history.(false)
        {:ok, %{entries: full}} = history.(true)
        refute Enum.any?(active, &(&1.chat_id == chat))
        assert Enum.any?(full, &(&1.chat_id == chat and &1.task_id == task.id))
      else
        assert {:error, :invalid_payload} = put(c, chat, unlinked.revision, update, mutation),
               "expected #{inspect(mode)} to be rejected"

        stored = Repo.get!(ChatCatalogEntry, unlinked.id)
        assert {stored.task_id, stored.revision} == {nil, unlinked.revision}

        # A rejection consumes neither the revision nor the mutation ID, so the
        # desktop can replay the same mutation once the server accepts it.
        assert {:ok, %{status: "accepted", entry: replayed}} =
                 put(
                   c,
                   chat,
                   unlinked.revision,
                   put_in(update, ["metadata", "permissionMode"], "bypassPermissions"),
                   mutation
                 )

        assert replayed.task_id == task.id
      end
    end
  end

  defp drain(acc) do
    receive do
      {:query, q} -> drain([q | acc])
    after
      0 -> acc
    end
  end
end
