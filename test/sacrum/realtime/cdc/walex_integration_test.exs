defmodule Sacrum.Realtime.Cdc.WalExIntegrationTest do
  use ExUnit.Case, async: false

  import Sacrum.CdcAssertions
  import Phoenix.ChannelTest, only: [socket: 3]

  @endpoint SacrumWeb.Endpoint
  import Sacrum.DataCase, only: [workflow_step_attrs: 1]
  import Sacrum.TestWorkspace

  alias Ecto.Adapters.SQL.Sandbox
  alias Sacrum.Accounts
  alias Sacrum.Accounts.SessionLogs.Ingestion
  alias Sacrum.Orchestrator.{ExecutionDispatcher, FSMData}
  alias Sacrum.Orchestrator.Routing.RouteStep
  alias Sacrum.Realtime.Cdc.{Config, ReplicationGate}
  alias Sacrum.Repo

  alias Sacrum.Repo.Schemas.{
    ChatCatalogEntry,
    CodeRef,
    StepExecution,
    StepTransition,
    Task,
    TaskRun
  }

  alias Sacrum.Routing.RouteConfig

  alias Sacrum.Repo.{
    CodeRefs,
    ArtifactLinks,
    Artifacts,
    Projects,
    SessionLogs,
    StepTransitions,
    TaskDependencies,
    TaskRuns,
    TaskSections,
    Tasks,
    WorkflowSteps,
    WorkflowTransitions,
    Workflows
  }

  alias Sacrum.Repo.Users

  setup context do
    committed_db(&cleanup_committed_cdc_rows/0)

    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    {walex, slot} = start_consumer!(&put_transaction_budget(&1, context[:transaction_budget]))

    on_exit(fn ->
      shut_down_walex(walex)
      drop_replication_slot(slot)
    end)
  end

  defp put_transaction_budget(config, nil), do: config

  defp put_transaction_budget(config, limits) do
    Keyword.put(config, :message_middleware, ReplicationGate.middleware(limits))
  end

  defp shut_down_walex(walex) do
    if Process.alive?(walex) do
      ref = Process.monitor(walex)
      Process.exit(walex, :shutdown)

      receive do
        {:DOWN, ^ref, :process, ^walex, _reason} -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  defp drop_replication_slot(slot) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!(
        """
        SELECT pg_terminate_backend(active_pid)
        FROM pg_replication_slots
        WHERE slot_name = $1 AND active_pid IS NOT NULL
        """,
        [slot]
      )

      Repo.query!(
        """
        SELECT pg_drop_replication_slot(slot_name)
        FROM pg_replication_slots
        WHERE slot_name = $1
        """,
        [slot]
      )
    end)
  rescue
    _ -> :ok
  end

  test "committed task inserts, updates, and deletes are projected to default clients" do
    with_project(fn _user, project ->
      :ok = subscribe_project(project.id)

      {:ok, task} = Tasks.insert(project, %{title: "CDC task"})

      created_payload =
        assert_project_broadcast(
          "task_created",
          %{
            id: task.id,
            title: "CDC task",
            project_id: project.id
          },
          1_000
        )

      assert created_payload.run_controls == %{
               runnable: true,
               stoppable: false,
               disabled_reason_code: nil,
               disabled_reason: nil,
               active_run: nil
             }

      {:ok, updated_task} =
        task
        |> Task.update_changeset(%{title: "CDC task updated"})
        |> Tasks.update()

      updated_payload =
        assert_project_broadcast(
          "task_updated",
          %{
            id: task.id,
            title: "CDC task updated",
            project_id: project.id
          },
          1_000
        )

      assert updated_payload.previous == %{}

      {:ok, _deleted_task} = Tasks.delete(updated_task)

      assert_project_broadcast(
        "task_deleted",
        %{
          id: task.id
        },
        1_000
      )
    end)
  end

  test "task deletion projects cleared catalog links at a newer revision" do
    with_project(fn user, project ->
      :ok = subscribe_project(project.id)
      machine = Ecto.UUID.generate()
      {:ok, _} = Accounts.ChatCatalog.register(user.id, machine)
      {:ok, task} = Tasks.insert(project, %{title: "Catalog association"})

      {:ok, %{entry: entry}} =
        Accounts.ChatCatalog.put(
          user.id,
          project.id,
          machine,
          "task-deletion",
          0,
          Ecto.UUID.generate(),
          %{"task_id" => task.id, "metadata" => %{"title" => "Keep chat"}}
        )

      assert_project_broadcast(
        "chat_catalog_created",
        %{chat_id: entry.chat_id, revision: entry.revision, status: "idle"},
        1_000
      )

      {:ok, %{entry: working}} =
        Accounts.ChatCatalog.put(
          user.id,
          project.id,
          machine,
          entry.chat_id,
          entry.revision,
          Ecto.UUID.generate(),
          %{"status" => "working"}
        )

      assert_project_broadcast(
        "chat_catalog_updated",
        %{chat_id: entry.chat_id, revision: working.revision, status: "working"},
        1_000
      )

      {:ok, _} = Tasks.delete(task)
      cleared = Repo.get!(ChatCatalogEntry, entry.id)
      assert cleared.task_id == nil
      assert cleared.revision > entry.revision
      assert cleared.status == :working

      assert_project_broadcast(
        "chat_catalog_updated",
        %{
          chat_id: entry.chat_id,
          installation_id: machine,
          revision: cleared.revision,
          payload: ChatCatalogEntry.payload(cleared)
        },
        1_000
      )

      {:ok, %{entry: idle}} =
        Accounts.ChatCatalog.put(
          user.id,
          project.id,
          machine,
          entry.chat_id,
          cleared.revision,
          Ecto.UUID.generate(),
          %{"status" => "idle"}
        )

      assert_project_broadcast(
        "chat_catalog_updated",
        %{chat_id: entry.chat_id, revision: idle.revision, status: "idle"},
        1_000
      )
    end)
  end

  test "committed discussion catalog updates broadcast the thread and parent links" do
    with_project(fn user, project ->
      machine = Ecto.UUID.generate()
      thread_id = Ecto.UUID.generate()
      {:ok, _} = Accounts.ChatCatalog.register(user.id, machine)

      put_chat = fn chat_id, revision, payload ->
        Accounts.ChatCatalog.put(
          user.id,
          project.id,
          machine,
          chat_id,
          revision,
          Ecto.UUID.generate(),
          payload
        )
      end

      assert {:ok, _} = put_chat.("parent", 0, %{})

      assert {:ok, %{status: :accepted}} =
               Accounts.ReviewThreads.put(
                 user.id,
                 project.id,
                 machine,
                 thread_id,
                 0,
                 Ecto.UUID.generate(),
                 %{
                   "parent_chat_id" => "parent",
                   "path" => "lib/example.ex",
                   "side" => "RIGHT",
                   "home_kind" => "worktree",
                   "original_commit_id" => String.duplicate("a", 40),
                   "original_blob_id" => String.duplicate("b", 40),
                   "original_start_line" => 2,
                   "original_line" => 2,
                   "start_line" => 2,
                   "line" => 2
                 }
               )

      :ok = subscribe_project(project.id)

      assert {:ok, %{status: "accepted", entry: %{revision: 1}}} =
               put_chat.("discussion", 0, %{
                 "metadata" => %{"kind" => "discussion"},
                 "parent_chat_id" => "parent",
                 "review_thread_id" => thread_id
               })

      assert {:ok, %{status: "accepted", entry: %{revision: 2}}} =
               put_chat.("discussion", 1, %{"status" => "working"})

      broadcast =
        assert_project_broadcast(
          "chat_catalog_updated",
          %{chat_id: "discussion", installation_id: machine, revision: 2, status: "working"},
          1_000
        )

      assert %{
               "metadata" => %{"kind" => "discussion"} = metadata,
               "parent_chat_id" => "parent",
               "review_thread_id" => ^thread_id
             } = broadcast.payload

      refute Map.has_key?(metadata, "title")
    end)
  end

  test "a committed catalog move notifies both projects for every moved row" do
    with_project(fn user, source ->
      {:ok, destination} = Projects.insert(user, %{name: "Move destination"})
      machine = Ecto.UUID.generate()
      {:ok, _} = Accounts.ChatCatalog.register(user.id, machine)

      for {chat_id, payload} <- [{"root", %{}}, {"child", %{"parent_chat_id" => "root"}}] do
        {:ok, _} =
          Accounts.ChatCatalog.put(
            user.id,
            source.id,
            machine,
            chat_id,
            0,
            Ecto.UUID.generate(),
            payload
          )
      end

      :ok = subscribe_project(source.id)
      :ok = subscribe_project(destination.id)

      {:ok, %{status: "accepted", entries: entries}} =
        Accounts.ChatCatalog.move(
          user.id,
          machine,
          "root",
          source.id,
          destination.id,
          1,
          Ecto.UUID.generate()
        )

      for entry <- entries do
        chat_id = entry.chat_id
        source_id = source.id
        destination_id = destination.id
        expected = ChatCatalogEntry.payload(entry)

        assert_receive %Phoenix.Socket.Broadcast{
                         event: "chat_catalog_updated",
                         payload: %{chat_id: ^chat_id, project_id: ^destination_id} = updated
                       },
                       1_000

        assert_receive %Phoenix.Socket.Broadcast{
                         event: "chat_catalog_moved",
                         payload: %{chat_id: ^chat_id, project_id: ^source_id} = moved
                       },
                       1_000

        for payload <- [updated, moved] do
          assert {payload.installation_id, payload.revision, payload.payload} ==
                   {machine, 2, expected}
        end

        assert moved.destination_project_id == destination_id
      end
    end)
  end

  test "review thread CDC matches snapshots for writes, trigger revisions and cascade deletes" do
    with_project(fn user, project ->
      machine = Ecto.UUID.generate()
      thread_id = Ecto.UUID.generate()
      mutation_id = Ecto.UUID.generate()
      {:ok, _} = Accounts.ChatCatalog.register(user.id, machine)

      {:ok, %{entry: parent}} =
        Accounts.ChatCatalog.put(
          user.id,
          project.id,
          machine,
          "parent",
          0,
          Ecto.UUID.generate(),
          %{}
        )

      :ok = subscribe_project(project.id)
      :ok = subscribe_account(user.id)
      :ok = subscribe_account(Ecto.UUID.generate())

      payload = %{
        "parent_chat_id" => "parent",
        "path" => "lib/example.ex",
        "side" => "LEFT",
        "home_kind" => "tool_call",
        "tool_use_id" => "tool-1",
        "original_commit_id" => String.duplicate("a", 40),
        "original_blob_id" => String.duplicate("b", 64),
        "original_start_line" => 2,
        "original_line" => 4,
        "start_line" => 3,
        "line" => 5,
        "links" => [
          %{"kind" => "posted", "thread_id" => "PRRT_kwDOAbc", "comment_id" => "PRRC_kwDOAbc"},
          %{"kind" => "context", "thread_id" => "PRRT_kwDOAbc", "comment_id" => nil}
        ]
      }

      writers =
        for normalize <- [&Function.identity/1, &String.upcase/1] do
          Elixir.Task.async(fn ->
            committed_db(fn ->
              Accounts.ReviewThreads.put(
                user.id,
                project.id,
                normalize.(machine),
                normalize.(thread_id),
                0,
                normalize.(mutation_id),
                payload
              )
            end)
          end)
        end

      assert [
               {:ok, %{status: :accepted, entry: %{revision: 1} = original}},
               {:ok, %{status: :accepted, entry: duplicate}}
             ] = Elixir.Task.await_many(writers)

      assert duplicate == original
      assert original.payload["links"] == payload["links"]

      assert {:ok, %{entries: [^original]}} =
               Accounts.ReviewThreads.list(user.id, project.id, machine, nil, 100)

      assert_review_thread_broadcasts(user.id, project.id, "review_thread_created", original)

      query = Sacrum.Repo.ReviewThreads.scope(user.id, project.id, machine)
      assert {1, _} = Repo.update_all(query, set: [outdated_noted: true])

      assert {:ok, %{entries: [%{revision: 2} = updated]}} =
               Accounts.ReviewThreads.list(user.id, project.id, machine, nil, 100)

      assert_review_thread_broadcasts(user.id, project.id, "review_thread_updated", updated)

      assert {:ok, %{status: :accepted, entry: ^updated}} =
               Accounts.ReviewThreads.put(
                 user.id,
                 project.id,
                 machine,
                 thread_id,
                 0,
                 mutation_id,
                 payload
               )

      assert {1, _} = Repo.update_all(query, set: [deleted: true])

      assert {:ok, %{entries: [%{revision: 3} = tombstone]}} =
               Accounts.ReviewThreads.list(user.id, project.id, machine, nil, 100)

      assert tombstone.payload["deleted"]
      assert_review_thread_broadcasts(user.id, project.id, "review_thread_deleted", tombstone)

      assert {:ok, %{status: :accepted, entry: live}} =
               Accounts.ReviewThreads.put(
                 user.id,
                 project.id,
                 machine,
                 Ecto.UUID.generate(),
                 0,
                 Ecto.UUID.generate(),
                 payload
               )

      refute live.payload["deleted"]
      assert_review_thread_broadcasts(user.id, project.id, "review_thread_created", live)

      Repo.delete!(parent)
      assert_review_thread_broadcasts(user.id, project.id, "review_thread_deleted", tombstone)
      assert_review_thread_broadcasts(user.id, project.id, "review_thread_deleted", live)

      assert {:ok, %{entries: []}} =
               Accounts.ReviewThreads.list(user.id, project.id, machine, nil, 100)

      for event <- ~w(review_thread_created review_thread_updated review_thread_deleted) do
        refute_receive %Phoenix.Socket.Broadcast{event: ^event}
      end
    end)
  end

  test "chat and thread tombstones cascade once and publish committed revisions" do
    with_project(fn user, project ->
      machine = Ecto.UUID.generate()
      {:ok, _} = Accounts.ChatCatalog.register(user.id, machine)

      put_chat = fn id, revision, mutation_id, payload ->
        Accounts.ChatCatalog.put(user.id, project.id, machine, id, revision, mutation_id, payload)
      end

      put_thread = fn id, revision, mutation_id, payload ->
        Accounts.ReviewThreads.put(
          user.id,
          project.id,
          machine,
          id,
          revision,
          mutation_id,
          payload
        )
      end

      {:ok, %{entry: parent}} = put_chat.("parent", 0, Ecto.UUID.generate(), %{})

      {direct_thread, direct_discussion} =
        create_review_discussion(put_chat, put_thread, "direct-discussion")

      {cascaded_thread, cascaded_discussion} =
        create_review_discussion(put_chat, put_thread, "cascaded-discussion")

      :ok = subscribe_project(project.id)
      project_topic = "project:#{project.id}"
      delete = %{"deleted" => true}
      direct_mutation = Ecto.UUID.generate()

      assert {:ok, %{status: :accepted, entry: %{revision: 2, payload: tombstoned_payload}}} =
               put_thread.(direct_thread, 1, direct_mutation, delete)

      assert tombstoned_payload["deleted"]
      assert Repo.get!(ChatCatalogEntry, parent.id) == parent
      assert %{deleted: true, revision: 2} = Repo.get!(ChatCatalogEntry, direct_discussion.id)

      assert {:ok, %{status: :accepted, entry: %{revision: 2, payload: %{"deleted" => true}}}} =
               put_thread.(direct_thread, 1, direct_mutation, delete)

      assert {:error, changeset} =
               put_chat.("late-discussion", 0, Ecto.UUID.generate(), %{
                 "metadata" => %{"kind" => "discussion"},
                 "parent_chat_id" => "parent",
                 "review_thread_id" => direct_thread
               })

      assert {"does not exist", _} = changeset.errors[:review_thread_id]

      parent_mutation = Ecto.UUID.generate()

      for _ <- 1..2 do
        assert {:ok, %{status: "accepted", entry: %{revision: 2, deleted: true}}} =
                 put_chat.("parent", 1, parent_mutation, delete)
      end

      assert {:error, :not_found} =
               put_thread.(
                 Ecto.UUID.generate(),
                 0,
                 Ecto.UUID.generate(),
                 %{tombstoned_payload | "deleted" => false}
               )

      for {thread_id, discussion} <- [
            {direct_thread, direct_discussion},
            {cascaded_thread, cascaded_discussion}
          ] do
        assert %{deleted: true, revision: 2} =
                 Repo.get_by!(Sacrum.Repo.Schemas.ReviewThread,
                   id: thread_id,
                   user_id: user.id,
                   project_id: project.id,
                   installation_id: machine
                 )

        assert %{deleted: true, revision: 2, mutation_id: mutation_id} =
                 Repo.get!(ChatCatalogEntry, discussion.id)

        assert mutation_id != discussion.mutation_id

        assert_receive %Phoenix.Socket.Broadcast{
                         topic: ^project_topic,
                         event: "review_thread_deleted",
                         payload: %{thread_id: ^thread_id, revision: 2}
                       },
                       1_000

        chat_id = discussion.chat_id

        assert_receive %Phoenix.Socket.Broadcast{
                         topic: ^project_topic,
                         event: "chat_catalog_updated",
                         payload: %{chat_id: ^chat_id, revision: 2, payload: %{"deleted" => true}}
                       },
                       1_000
      end

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^project_topic,
                       event: "chat_catalog_updated",
                       payload: %{chat_id: "parent", revision: 2, payload: %{"deleted" => true}}
                     },
                     1_000

      for {thread_id, count} <- [{direct_thread, 2}, {cascaded_thread, 1}] do
        assert %{rows: [[^count]]} =
                 Repo.query!(
                   "SELECT count(*) FROM review_thread_mutations WHERE thread_id = $1",
                   [
                     Ecto.UUID.dump!(thread_id)
                   ]
                 )
      end

      refute_receive %Phoenix.Socket.Broadcast{
        topic: ^project_topic,
        event: "review_thread_deleted"
      }

      refute_receive %Phoenix.Socket.Broadcast{
        topic: ^project_topic,
        event: "chat_catalog_updated"
      }
    end)
  end

  defp create_review_discussion(put_chat, put_thread, chat_id) do
    thread_id = Ecto.UUID.generate()

    {:ok, %{status: :accepted}} =
      put_thread.(thread_id, 0, Ecto.UUID.generate(), %{
        "parent_chat_id" => "parent",
        "path" => "lib/example.ex",
        "side" => "RIGHT",
        "home_kind" => "worktree",
        "original_commit_id" => String.duplicate("a", 40),
        "original_blob_id" => String.duplicate("b", 40),
        "original_start_line" => 2,
        "original_line" => 2,
        "start_line" => 2,
        "line" => 2
      })

    {:ok, %{entry: discussion}} =
      put_chat.(chat_id, 0, Ecto.UUID.generate(), %{
        "metadata" => %{"kind" => "discussion"},
        "parent_chat_id" => "parent",
        "review_thread_id" => thread_id
      })

    {thread_id, discussion}
  end

  defp assert_review_thread_broadcasts(user_id, project_id, event, entry) do
    expected = Map.put(entry, :schema_version, 1)
    project_topic = "project:#{project_id}"
    account_topic = "account:#{user_id}"

    for topic <- [project_topic, account_topic] do
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: ^event, payload: ^expected},
                     1_000
    end
  end

  test "committed daemon lifecycle mutations are projected to every owner client" do
    with_project(fn user, _project ->
      :ok = subscribe_account(user.id)

      {:ok, daemon, bootstrap} = Accounts.Daemons.create(user.id, %{name: "Managed bot"})

      assert_account_broadcast(
        user.id,
        "daemon_created",
        %{
          id: daemon.id,
          status: "pending",
          name: "Managed bot",
          display_name: "Managed bot"
        },
        1_000
      )

      {:ok, renamed} = Accounts.Daemons.rename(user.id, daemon.id, %{name: "Renamed bot"})

      assert_account_broadcast(
        user.id,
        "daemon_updated",
        %{
          id: daemon.id,
          status: "pending",
          name: "Renamed bot",
          display_name: "Renamed bot"
        },
        1_000
      )

      {:ok, enrolled, _reconnect} =
        Accounts.Daemons.exchange_bootstrap(renamed.id, bootstrap)

      assert_account_broadcast(
        user.id,
        "daemon_updated",
        %{
          id: daemon.id,
          status: "active",
          name: "Renamed bot",
          display_name: "Renamed bot"
        },
        1_000
      )

      assert enrolled.status == "active"
      assert %DateTime{} = enrolled.enrolled_at

      {:ok, removable, _bootstrap} = Accounts.Daemons.create(user.id, %{name: "Retired bot"})
      assert_account_broadcast(user.id, "daemon_created", %{id: removable.id}, 1_000)

      {:ok, deleted} = Accounts.Daemons.unregister(user.id, removable.id)

      assert_account_broadcast(
        user.id,
        "daemon_deleted",
        %{
          id: removable.id,
          status: "pending",
          name: "Retired bot",
          display_name: "Retired bot"
        },
        1_000
      )

      assert deleted.id == removable.id
    end)
  end

  test "committed notifications project Markdown intact and cascade tombstones with their project" do
    with_project(fn user, project ->
      {other_user, other_project} = create_project()
      :ok = subscribe_project(project.id)
      :ok = subscribe_project(other_project.id)

      task_id = Ecto.UUID.generate()

      message =
        "Artifact [report](vtb://artifact/#{Ecto.UUID.generate()}) has been added to " <>
          "task [Notifying task](vtb://task/#{task_id})."

      {:ok, notification} =
        Accounts.Notifications.publish(user.id, project.id, %{
          message: message,
          severity: "info"
        })

      created =
        assert_project_broadcast(
          "notification_created",
          %{
            id: notification.id,
            project_id: project.id,
            message: message,
            severity: "info",
            read_at: nil
          },
          1_000
        )

      assert DateTime.compare(created.inserted_at, notification.inserted_at) == :eq

      other_topic = "project:#{other_project.id}"
      refute_receive %Phoenix.Socket.Broadcast{topic: ^other_topic}

      {:ok, [%{read_at: read_at}]} = Accounts.Notifications.mark_read(user.id, [notification.id])

      updated =
        assert_project_broadcast(
          "notification_updated",
          %{id: notification.id, message: message},
          1_000
        )

      assert DateTime.compare(updated.read_at, read_at) == :eq

      {:ok, _deleted_project} = Accounts.Projects.delete(project)

      assert_project_broadcast(
        "notification_deleted",
        %{id: notification.id, project_id: project.id, message: message},
        1_000
      )

      cleanup_user(other_user.id)
    end)
  end

  test "committed artifact and attachment changes project complete payloads and cascade tombstones" do
    with_project(fn user, project ->
      :ok = subscribe_project(project.id)

      {:ok, artifact} =
        Artifacts.insert(user.id, project.id, %{
          filename: "conversation.jsonl",
          body: "{\"type\":\"message\",\"text\":\"first\"}"
        })

      assert_project_broadcast(
        "artifact_created",
        %{
          id: artifact.id,
          project_id: project.id,
          filename: "conversation.jsonl",
          body: "{\"type\":\"message\",\"text\":\"first\"}"
        },
        1_000
      )

      original_metadata = artifact_metadata("raw")

      {:ok, link} =
        ArtifactLinks.insert(user.id, project.id, artifact.id, %{
          subject_type: "project",
          subject_id: project.id,
          logical_name: "conversation",
          metadata: original_metadata
        })

      created_link_payload =
        assert_project_broadcast(
          "artifact_link_created",
          %{
            id: link.id,
            artifact_id: artifact.id,
            project_id: project.id,
            subject_type: "project",
            subject_id: project.id,
            logical_name: "conversation",
            metadata: original_metadata
          },
          1_000
        )

      assert Map.keys(created_link_payload) |> Enum.sort() == [
               :artifact_id,
               :id,
               :inserted_at,
               :logical_name,
               :metadata,
               :project_id,
               :schema_version,
               :subject_id,
               :subject_type,
               :updated_at
             ]

      {:ok, updated_artifact} =
        Artifacts.update(artifact, %{
          filename: "conversation-updated.jsonl",
          body: "{\"type\":\"message\",\"text\":\"updated\"}"
        })

      assert_project_broadcast(
        "artifact_updated",
        %{
          id: artifact.id,
          project_id: project.id,
          filename: "conversation-updated.jsonl",
          body: "{\"type\":\"message\",\"text\":\"updated\"}"
        },
        1_000
      )

      updated_metadata = artifact_metadata("transcript")

      {:ok, updated_link} =
        ArtifactLinks.update(link, %{
          logical_name: "rendered-conversation",
          metadata: updated_metadata
        })

      assert_project_broadcast(
        "artifact_link_updated",
        %{
          id: link.id,
          artifact_id: artifact.id,
          project_id: project.id,
          subject_type: "project",
          subject_id: project.id,
          logical_name: "rendered-conversation",
          metadata: updated_metadata
        },
        1_000
      )

      {:ok, _deleted_artifact} = Repo.delete(updated_artifact)

      deleted_link_payload =
        assert_project_broadcast(
          "artifact_link_deleted",
          %{
            id: updated_link.id,
            artifact_id: artifact.id,
            project_id: project.id,
            subject_type: "project",
            subject_id: project.id,
            logical_name: "rendered-conversation",
            metadata: updated_metadata
          },
          1_000
        )

      assert DateTime.compare(deleted_link_payload.inserted_at, updated_link.inserted_at) == :eq
      assert DateTime.compare(deleted_link_payload.updated_at, updated_link.updated_at) == :eq

      assert_project_broadcast(
        "artifact_deleted",
        %{
          id: artifact.id,
          project_id: project.id,
          filename: "conversation-updated.jsonl",
          body: "{\"type\":\"message\",\"text\":\"updated\"}"
        },
        1_000
      )
    end)
  end

  test "unchanged artifact link metadata does not emit artifact_link_updated CDC events" do
    with_project(fn user, project ->
      :ok = subscribe_project(project.id)

      original_metadata = artifact_metadata("raw")

      {:ok, artifact} =
        Artifacts.insert(user.id, project.id, %{filename: "presentation.md", body: "v1"})

      assert_project_broadcast("artifact_created", %{id: artifact.id}, 1_000)

      {:ok, link} =
        ArtifactLinks.insert(user.id, project.id, artifact.id, %{
          subject_type: "project",
          subject_id: project.id,
          logical_name: "presentation",
          metadata: original_metadata
        })

      assert_project_broadcast("artifact_link_created", %{id: link.id}, 1_000)

      {:ok, _unchanged} =
        Sacrum.Accounts.Artifacts.update(
          user.id,
          artifact.id,
          %{body: "v2"},
          %{logical_name: "presentation", metadata: original_metadata}
        )

      assert_project_broadcast("artifact_updated", %{id: artifact.id, body: "v2"}, 1_000)
      refute_project_broadcast("artifact_link_updated", 300)

      updated_metadata = artifact_metadata("rendered")

      {:ok, _changed} =
        Sacrum.Accounts.Artifacts.update(
          user.id,
          artifact.id,
          %{},
          %{metadata: updated_metadata}
        )

      assert_project_broadcast(
        "artifact_link_updated",
        %{
          id: link.id,
          artifact_id: artifact.id,
          project_id: project.id,
          logical_name: "presentation",
          metadata: updated_metadata
        },
        1_000
      )
    end)
  end

  test "task updates publish sparse previous bucket identity fields" do
    with_project(fn _user, project ->
      task = create_task(project, "CDC bucket identity task", %{})
      :ok = subscribe_project(project.id)

      {:ok, archived_task} =
        task
        |> Task.update_changeset(%{archived: true})
        |> Tasks.update()

      archived_payload =
        assert_project_broadcast(
          "task_updated",
          %{id: task.id, archived: true, project_id: project.id},
          1_000
        )

      assert archived_payload.previous == %{archived: false}

      {:ok, _ticket_task} =
        archived_task
        |> Task.update_changeset(%{level: "ticket"})
        |> Tasks.update()

      level_payload =
        assert_project_broadcast(
          "task_updated",
          %{id: task.id, level: "ticket", project_id: project.id},
          1_000
        )

      assert level_payload.previous == %{level: "task"}
    end)
  end

  test "task updates project controls from the current active run" do
    with_project(fn user, project ->
      task = create_task(project, "CDC active task", %{})
      {:ok, task_run} = TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})

      :ok = subscribe_project(project.id)

      {:ok, _updated_task} =
        task
        |> Task.update_changeset(%{title: "CDC active task updated"})
        |> Tasks.update()

      payload =
        assert_project_broadcast(
          "task_updated",
          %{id: task.id, title: "CDC active task updated", project_id: project.id},
          1_000
        )

      assert payload.run_controls.runnable == false
      assert payload.run_controls.stoppable == true
      assert payload.run_controls.disabled_reason_code == "active_run"
      assert payload.run_controls.disabled_reason == "Task already has an active run"
      assert payload.run_controls.active_run.id == task_run.id
      assert payload.run_controls.active_run.status == "queued"
    end)
  end

  test "dispatcher transaction emits compatible task and task run controls" do
    with_project(fn user, project ->
      {_workflow, step, _next_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC dispatched task", %{})
      {:ok, task_run} = TaskRuns.insert(user.id, project.id, task.id, %{status: :queued})
      task = Sacrum.Repo.Tasks.preload_for_rendering(task)

      :ok = subscribe_project(project.id)

      {:ok, execution} =
        ExecutionDispatcher.create_and_dispatch(task, step, task_run)

      assert_receive %Phoenix.Socket.Broadcast{event: "step_execution_created"}, 1_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "task_run_updated",
                       payload: task_run_payload
                     },
                     1_000

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "task_updated",
                       payload: task_payload
                     },
                     1_000

      assert task_run_payload.id == task_run.id
      assert task_run_payload.status == "executing"
      assert task_run_payload.latest_step_execution_id == execution.id
      assert task_payload.id == task.id
      assert task_payload.run_controls == task_run_payload.run_controls
      assert task_payload.run_controls.runnable == false
      assert task_payload.run_controls.stoppable == false
      assert task_payload.run_controls.disabled_reason_code == "stale_active_run"
      assert task_payload.run_controls.active_run.id == task_run.id
      assert task_payload.run_controls.active_run.latest_step_execution_id == execution.id
    end)
  end

  test "committed workflow inserts and updates are projected" do
    with_project(fn _user, project ->
      :ok = subscribe_project(project.id)

      {:ok, workflow} =
        Workflows.insert(project, %{
          name: "CDC workflow",
          display_order: 2,
          factory_name: "CDC Factory"
        })

      _created_payload =
        assert_project_broadcast(
          "workflow_created",
          %{
            id: workflow.id,
            name: "CDC workflow",
            factory_name: "CDC Factory",
            project_id: project.id
          },
          1_000
        )

      {:ok, _updated_workflow} =
        Workflows.update(workflow, %{
          name: "CDC workflow updated",
          factory_name: "Updated CDC Factory"
        })

      _updated_payload =
        assert_project_broadcast(
          "workflow_updated",
          %{
            id: workflow.id,
            name: "CDC workflow updated",
            factory_name: "Updated CDC Factory",
            project_id: project.id
          },
          1_000
        )
    end)
  end

  test "committed workflow deletes are projected" do
    with_project(fn _user, project ->
      :ok = subscribe_project(project.id)

      {:ok, workflow} = Workflows.insert(project, %{name: "CDC delete workflow"})

      assert_project_broadcast(
        "workflow_created",
        %{
          id: workflow.id,
          project_id: project.id
        },
        1_000
      )

      {:ok, _deleted_workflow} = Workflows.delete(workflow)

      assert_project_broadcast(
        "workflow_deleted",
        %{id: workflow.id},
        1_000
      )
    end)
  end

  test "committed workflow step inserts and updates are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)

      :ok = subscribe_project(project.id)

      {:ok, step} =
        WorkflowSteps.insert(
          workflow,
          workflow_step_attrs(%{
            name: "CDC created step",
            step_order: 3,
            step_type: "llm_inference"
          })
        )

      _created_payload =
        assert_project_broadcast(
          "step_created",
          %{
            id: step.id,
            name: "CDC created step",
            workflow_id: workflow.id,
            project_id: project.id
          },
          1_000
        )

      {:ok, _updated_step} = WorkflowSteps.update(step, %{name: "CDC updated step"})

      _updated_payload =
        assert_project_broadcast(
          "step_updated",
          %{
            id: step.id,
            name: "CDC updated step",
            workflow_id: workflow.id,
            project_id: project.id
          },
          1_000
        )
    end)
  end

  test "committed route_config updates are projected losslessly" do
    with_project(fn user, project ->
      {workflow, first_step, second_step} = create_workflow_with_steps(user, project)

      {:ok, first_step} =
        WorkflowSteps.update(first_step, %{
          config: %{"output_schema" => cdc_predecessor_schema()}
        })

      {:ok, route} =
        WorkflowSteps.insert(
          workflow,
          workflow_step_attrs(%{
            name: "CDC route",
            step_order: 3,
            step_type: "route",
            config: %{"route_config" => cdc_route_config(second_step.id, "before")}
          })
        )

      {:ok, _} =
        StepTransitions.insert(user.id, %{
          from_step_id: first_step.id,
          to_step_id: route.id,
          project_id: project.id
        })

      {:ok, _} =
        StepTransitions.insert(user.id, %{
          from_step_id: route.id,
          to_step_id: second_step.id,
          project_id: project.id
        })

      route_config = cdc_route_config(second_step.id)
      :ok = subscribe_project(project.id)

      {:ok, updated_step} =
        WorkflowSteps.update(route, %{config: %{"route_config" => route_config}})

      assert updated_step.config.route_config == route_config

      assert_project_broadcast(
        "step_updated",
        %{
          id: route.id,
          config: %{"__type__" => "route", "version" => 1, "route_config" => route_config},
          workflow_id: workflow.id,
          project_id: project.id
        },
        1_000
      )
    end)
  end

  test "committed workflow step deletes are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)

      {:ok, step} =
        WorkflowSteps.insert(
          workflow,
          workflow_step_attrs(%{
            name: "CDC step delete",
            step_order: 3,
            step_type: "llm_inference"
          })
        )

      :ok = subscribe_project(project.id)

      {:ok, _deleted_step} = Repo.delete(step)

      assert_project_broadcast(
        "step_deleted",
        %{
          id: step.id,
          workflow_id: workflow.id
        },
        1_000
      )
    end)
  end

  test "committed step transition inserts and deletes are projected" do
    with_project(fn user, project ->
      {_workflow, from_step, to_step} = create_workflow_with_steps(user, project)

      :ok = subscribe_project(project.id)

      {:ok, transition} =
        StepTransitions.insert(user.id, %{
          from_step_id: from_step.id,
          to_step_id: to_step.id,
          project_id: project.id,
          label: "continue"
        })

      assert_project_broadcast(
        "step_transition_created",
        %{
          id: transition.id,
          from_step_id: from_step.id,
          to_step_id: to_step.id,
          project_id: project.id
        },
        1_000
      )

      {:ok, updated_transition} =
        transition
        |> StepTransition.update_changeset(%{label: "resume", session: %{"mode" => "fork"}})
        |> StepTransitions.update()

      assert_project_broadcast(
        "step_transition_updated",
        %{
          id: transition.id,
          from_step_id: from_step.id,
          to_step_id: to_step.id,
          label: "resume",
          session: %{"mode" => "fork"},
          project_id: project.id
        },
        1_000
      )

      {:ok, _deleted_transition} = Repo.delete(updated_transition)

      assert_project_broadcast(
        "step_transition_deleted",
        %{
          id: transition.id,
          from_step_id: from_step.id,
          to_step_id: to_step.id,
          project_id: project.id
        },
        1_000
      )
    end)
  end

  test "committed workflow transition inserts and deletes are projected" do
    with_project(fn user, project ->
      {source_workflow, _source_step, _second_step} = create_workflow_with_steps(user, project)
      {target_workflow, target_step, _unused_step} = create_workflow_with_steps(user, project)

      :ok = subscribe_project(project.id)

      {:ok, transition} =
        WorkflowTransitions.insert(user.id, %{
          from_workflow_id: source_workflow.id,
          to_workflow_id: target_workflow.id,
          target_step_id: target_step.id,
          project_id: project.id,
          label: "handoff"
        })

      assert_project_broadcast(
        "workflow_transition_created",
        %{
          id: transition.id,
          from_workflow_id: source_workflow.id,
          to_workflow_id: target_workflow.id,
          target_step_id: target_step.id,
          project_id: project.id
        },
        1_000
      )

      {:ok, _deleted_transition} = Repo.delete(transition)

      assert_project_broadcast(
        "workflow_transition_deleted",
        %{
          id: transition.id,
          from_workflow_id: source_workflow.id,
          to_workflow_id: target_workflow.id,
          target_step_id: target_step.id,
          project_id: project.id
        },
        1_000
      )
    end)
  end

  test "committed task parent changes are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)
      parent = create_task(project, "CDC parent", %{workflow_id: workflow.id})
      child = create_task(project, "CDC child", %{workflow_id: workflow.id})

      :ok = subscribe_project(project.id)

      {:ok, _parented_child} = Accounts.Tasks.update(child, %{parent_id: parent.id})

      assert_project_broadcast(
        "task_parent_changed",
        %{
          task_id: child.id,
          project_id: project.id,
          from_parent_id: nil,
          to_parent_id: parent.id,
          level: "task"
        },
        1_000
      )
    end)
  end

  test "committed manual task step changes are projected" do
    with_project(fn user, project ->
      {workflow, first_step, second_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC step move", %{workflow_id: workflow.id})

      :ok = subscribe_project(project.id)

      {:ok, _moved_task} =
        task
        |> Task.assign_workflow_changeset(workflow.id, second_step.id)
        |> Repo.update()

      assert_project_broadcast(
        "task_step_changed",
        %{
          task_id: task.id,
          from_step_id: first_step.id,
          to_step_id: second_step.id,
          workflow_id: workflow.id,
          level: "task"
        },
        1_000
      )
    end)
  end

  test "committed task dependency inserts and deletes are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC dependent", %{workflow_id: workflow.id})
      blocker = create_task(project, "CDC blocker", %{workflow_id: workflow.id})

      :ok = subscribe_project(project.id)

      {:ok, dependency} = TaskDependencies.add_dependency(task, blocker)

      assert_project_broadcast(
        "task_dependency_created",
        %{
          id: dependency.id,
          task_id: task.id,
          depends_on_id: blocker.id,
          project_id: project.id
        },
        1_000
      )

      {:ok, _deleted_dependency} = TaskDependencies.remove_dependency(task, blocker)

      assert_project_broadcast(
        "task_dependency_deleted",
        %{
          id: dependency.id,
          task_id: task.id,
          depends_on_id: blocker.id,
          project_id: project.id
        },
        1_000
      )
    end)
  end

  test "committed edges between projects are projected to the blocker's project" do
    with_project(fn user, project ->
      {:ok, blocker_project} = Projects.insert(user, %{name: "CDC blocker project"})
      task = create_task(project, "CDC dependent", %{})
      blocker = create_task(blocker_project, "CDC blocker", %{})
      :ok = subscribe_project(blocker_project.id)

      {:ok, dependency} = TaskDependencies.add_dependency(task, blocker)

      edge = %{
        id: dependency.id,
        task_id: task.id,
        depends_on_id: blocker.id,
        project_id: project.id,
        depends_on_project_id: blocker_project.id
      }

      assert_project_broadcast("task_dependency_created", edge, 1_000)

      # The tombstone still names both projects after its blocker is gone.
      {:ok, _} = Repo.delete(blocker)
      assert_project_broadcast("task_dependency_deleted", edge, 1_000)
    end)
  end

  test "committed task section inserts and updates are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC section task", %{workflow_id: workflow.id})

      :ok = subscribe_project(project.id)

      {:ok, section} =
        TaskSections.insert(task, %{
          section_type: "context",
          content: "CDC section",
          section_order: 1
        })

      assert_project_broadcast(
        "section_created",
        %{
          id: section.id,
          task_id: task.id,
          project_id: project.id,
          content: "CDC section"
        },
        1_000
      )

      {:ok, _updated_section} = TaskSections.update(section, %{content: "CDC section updated"})

      assert_project_broadcast(
        "section_updated",
        %{
          id: section.id,
          task_id: task.id,
          project_id: project.id,
          content: "CDC section updated"
        },
        1_000
      )
    end)
  end

  test "committed task section deletes are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC section delete task", %{workflow_id: workflow.id})

      {:ok, section} =
        TaskSections.insert(task, %{
          section_type: "context",
          content: "CDC section",
          section_order: 1
        })

      :ok = subscribe_project(project.id)

      {:ok, _deleted_section} = TaskSections.delete(section)

      assert_project_broadcast(
        "section_deleted",
        %{
          id: section.id,
          task_id: task.id
        },
        1_000
      )
    end)
  end

  test "committed code ref inserts and updates are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC code ref task", %{workflow_id: workflow.id})

      :ok = subscribe_project(project.id)

      {:ok, code_ref} =
        CodeRefs.insert_for_task(task, %{
          path: "lib/sacrum/realtime/cdc/projector.ex",
          line_start: 1,
          line_end: 5,
          name: "CDC projector"
        })

      assert_project_broadcast(
        "code_ref_created",
        %{
          id: code_ref.id,
          task_id: task.id,
          project_id: project.id,
          path: "lib/sacrum/realtime/cdc/projector.ex"
        },
        1_000
      )

      {:ok, _updated_code_ref} =
        code_ref
        |> CodeRef.changeset(%{name: "CDC projector updated", line_end: 10})
        |> Repo.update()

      assert_project_broadcast(
        "code_ref_updated",
        %{
          id: code_ref.id,
          task_id: task.id,
          project_id: project.id,
          name: "CDC projector updated",
          line_end: 10
        },
        1_000
      )
    end)
  end

  test "committed code ref deletes are projected" do
    with_project(fn user, project ->
      {workflow, _first_step, _second_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC code ref delete task", %{workflow_id: workflow.id})

      {:ok, code_ref} =
        CodeRefs.insert_for_task(task, %{
          path: "lib/sacrum/realtime/cdc/projector.ex",
          line_start: 1,
          line_end: 5,
          name: "CDC projector"
        })

      :ok = subscribe_project(project.id)

      {:ok, _deleted_code_ref} = Repo.delete(code_ref)

      assert_project_broadcast(
        "code_ref_deleted",
        %{
          id: code_ref.id,
          task_id: task.id,
          project_id: project.id,
          path: "lib/sacrum/realtime/cdc/projector.ex"
        },
        1_000
      )
    end)
  end

  test "committed task run inserts and terminal updates are projected" do
    with_project(fn user, project ->
      {workflow, step, _next_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC task run", %{workflow_id: workflow.id})

      :ok = subscribe_project(project.id)

      {:ok, task_run} = TaskRuns.insert(user.id, project.id, task.id, %{status: :executing})

      assert_project_broadcast(
        "task_run_created",
        %{
          id: task_run.id,
          task_id: task.id,
          project_id: project.id,
          status: "executing"
        },
        1_000
      )

      assert_project_broadcast(
        "task_run_step_changed",
        %{
          task_run_id: task_run.id,
          task_id: task.id,
          from_step_id: nil,
          to_step_id: step.id,
          status: "executing",
          level: "task"
        },
        1_000
      )

      {:ok, _completed_task_run} =
        TaskRuns.update(task_run, %{
          status: :completed,
          outcome_kind: "step_completed",
          outcome_context: %{"source" => "cdc-test"}
        })

      assert_project_broadcast(
        "task_run_updated",
        %{
          id: task_run.id,
          task_id: task.id,
          project_id: project.id,
          status: "completed"
        },
        1_000
      )

      assert_project_broadcast(
        "task_run_step_changed",
        %{
          task_run_id: task_run.id,
          task_id: task.id,
          from_step_id: step.id,
          to_step_id: nil,
          status: "completed",
          level: "task"
        },
        1_000
      )
    end)
  end

  test "committed step execution inserts and status changes are projected" do
    with_project(fn user, project ->
      {workflow, step, _next_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC execution", %{workflow_id: workflow.id})
      {:ok, task_run} = TaskRuns.insert(user.id, project.id, task.id, %{status: :executing})

      :ok = subscribe_project(project.id)

      {:ok, execution} =
        %StepExecution{user_id: user.id, task_id: task.id, project_id: project.id}
        |> StepExecution.create_changeset(%{
          task_id: task.id,
          task_run_id: task_run.id,
          workflow_id: workflow.id,
          step_id: step.id,
          step_name: step.name,
          status: "started"
        })
        |> Repo.insert()

      assert_project_broadcast(
        "step_execution_created",
        %{
          id: execution.id,
          task_id: task.id,
          task_run_id: task_run.id,
          project_id: project.id,
          status: "started"
        },
        1_000
      )

      {:ok, _updated_execution} =
        execution
        |> StepExecution.update_changeset(%{status: "completed"})
        |> Repo.update()

      assert_project_broadcast(
        "step_execution_status_changed",
        %{
          id: execution.id,
          task_id: task.id,
          task_run_id: task_run.id,
          status: "completed",
          project_id: project.id
        },
        1_000
      )
    end)
  end

  test "committed local route executions project the canonical RouteAudit" do
    with_project(fn user, project ->
      :ok = subscribe_project(project.id)
      committed = commit_local_route(user, project)

      assert get_in(committed.execution.context, [
               "route",
               "context",
               "previous_output",
               "route",
               "handoff"
             ]) == committed.source_handoff

      assert committed.execution.handoff == committed.handoff
      refute committed.handoff == committed.source_handoff

      assert_project_broadcast(
        "step_execution_created",
        %{
          id: committed.execution.id,
          task_id: committed.task.id,
          project_id: project.id,
          status: "completed",
          context: committed.execution.context,
          transition_result: committed.execution.transition_result,
          handoff: committed.handoff
        },
        1_000
      )
    end)
  end

  @tag transaction_budget: [max_changes: 3, max_bytes: 1_000_000]
  test "an oversized transaction is skipped as a gap that disconnects its owner while later commits keep projecting" do
    with_project(fn user, project ->
      :ok = subscribe_project(project.id)
      :ok = SacrumWeb.Endpoint.subscribe("user_socket:#{user.id}")
      attach_transaction_skipped_handler()

      {:ok, _bulk} = Repo.transaction(fn -> insert_tasks(project, "Bulk", 4) end)
      {:ok, survivor} = Tasks.insert(project, %{title: "After the gap"})

      assert_transaction_skipped_and_resumed(user, survivor)
    end)
  end

  test "a durable slot restarted behind an oversized transaction skips it instead of crash-looping" do
    with_project(fn user, project ->
      stop_supervised!(WalEx.Supervisor)

      slot = "sacrum_cdc_backlog_#{System.unique_integer([:positive])}"
      Repo.query!("SELECT pg_create_logical_replication_slot($1, 'pgoutput')", [slot])
      on_exit(fn -> drop_replication_slot(slot) end)

      {:ok, _bulk} = Repo.transaction(fn -> insert_tasks(project, "Backlog", 4) end)
      {:ok, survivor} = Tasks.insert(project, %{title: "After the backlog"})

      :ok = subscribe_project(project.id)
      :ok = SacrumWeb.Endpoint.subscribe("user_socket:#{user.id}")
      attach_transaction_skipped_handler()

      config =
        Config.walex_config()
        |> Keyword.put(:slot_name, slot)
        |> Keyword.put(:durable_slot, true)
        |> put_transaction_budget(max_changes: 3, max_bytes: 1_000_000)

      start_supervised!({WalEx.Supervisor, config})

      assert_transaction_skipped_and_resumed(user, survivor)
    end)
  end

  defp insert_tasks(project, prefix, count) do
    for index <- 1..count do
      {:ok, task} = Tasks.insert(project, %{title: "#{prefix} #{index}"})
      task
    end
  end

  defp attach_transaction_skipped_handler do
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:sacrum, :cdc, :transaction_skipped],
      fn _event, measurements, _metadata, _config ->
        send(test_pid, {:transaction_skipped, measurements})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp assert_transaction_skipped_and_resumed(user, survivor) do
    socket_topic = "user_socket:#{user.id}"

    assert_receive {:transaction_skipped, %{changes: changes, bytes: bytes}}, 10_000
    assert changes >= 4
    assert bytes > 0

    assert_receive %Phoenix.Socket.Broadcast{topic: ^socket_topic, event: "disconnect"}, 1_000

    assert_receive %Phoenix.Socket.Broadcast{event: "task_created", payload: created}, 10_000
    assert created.id == survivor.id
  end

  test "session logs are broadcast once on acceptance and stored under their live id" do
    with_project(fn user, project ->
      {workflow, step, _next_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC text deltas", %{workflow_id: workflow.id})

      {:ok, execution} =
        %StepExecution{user_id: user.id, task_id: task.id, project_id: project.id}
        |> StepExecution.create_changeset(%{
          task_id: task.id,
          workflow_id: workflow.id,
          step_id: step.id,
          step_name: step.name,
          status: "started"
        })
        |> Repo.insert()

      :ok = subscribe_project(project.id)

      ingest = fn event ->
        Accounts.SessionLogs.insert(user.id, Map.put(event, :step_execution_id, execution.id))
      end

      for {id, text} <- [{"delta-1", "Hel"}, {"delta-2", "lo"}] do
        delta = Sacrum.HarnessFixture.text(id, "delta", text)
        assert {:ok, %{id: log_id}} = ingest.(delta)

        assert_project_broadcast(
          "session_log_created",
          %{
            id: log_id,
            step_execution_id: execution.id,
            project_id: project.id,
            content: delta.content,
            logical_key: delta.logical_key
          }
        )
      end

      snapshot = Sacrum.HarnessFixture.text("snapshot", "snapshot", "Hello", sequence: 3)
      assert {:ok, log} = ingest.(snapshot)

      assert_project_broadcast(
        "session_log_created",
        %{id: log.id, content: snapshot.content, logical_key: snapshot.logical_key},
        1_000
      )

      assert Ingestion.flush(execution.id) == :flushed

      refute_project_broadcast("session_log_created", 200)

      assert {:ok, _late} = ingest.(Sacrum.HarnessFixture.text("late", "delta", "!"))
      refute_project_broadcast("session_log_created", 200)

      assert [%{id: persisted_id}] =
               SessionLogs.all(conditions: [step_execution_id: execution.id])

      assert persisted_id == log.id
    end)
  end

  test "immutable session log retries are broadcast live once" do
    with_project(fn user, project ->
      {workflow, step, _next_step} = create_workflow_with_steps(user, project)
      task = create_task(project, "CDC logical session log", %{workflow_id: workflow.id})

      {:ok, execution} =
        %StepExecution{user_id: user.id, task_id: task.id, project_id: project.id}
        |> StepExecution.create_changeset(%{
          task_id: task.id,
          workflow_id: workflow.id,
          step_id: step.id,
          step_name: step.name,
          status: "started"
        })
        |> Repo.insert()

      :ok = subscribe_project(project.id)

      attrs = Sacrum.HarnessFixture.attrs("first snapshot")

      first_log =
        run_graphql!(user, """
        mutation {
          createSessionLog(
            stepExecutionId: "#{execution.id}"
            logicalKey: "#{attrs.logical_key}"
            content: #{Jason.encode!(attrs.content)}
            format: "harness"
          ) { id content logicalKey }
        }
        """)
        |> get_in(["createSessionLog"])

      assert first_log["content"] == attrs.content
      assert first_log["logicalKey"] == attrs.logical_key

      assert_project_broadcast(
        "session_log_created",
        %{
          id: first_log["id"],
          step_execution_id: execution.id,
          project_id: project.id,
          content: attrs.content,
          logical_key: attrs.logical_key
        },
        1_000
      )

      second_log =
        run_graphql!(user, """
        mutation {
          createSessionLog(
            stepExecutionId: "#{execution.id}"
            logicalKey: "#{attrs.logical_key}"
            content: #{Jason.encode!(attrs.content)}
            format: "harness"
          ) { id content logicalKey }
        }
        """)
        |> get_in(["createSessionLog"])

      assert second_log["id"] == first_log["id"]
      assert second_log["content"] == attrs.content

      refute_project_broadcast("session_log_created", 100)

      listed_logs =
        run_graphql!(user, """
        {
          sessionLogs(stepExecutionId: "#{execution.id}") {
            id
            content
            logicalKey
          }
        }
        """)
        |> get_in(["sessionLogs"])

      assert [found] = listed_logs
      assert found["id"] == first_log["id"]
      assert found["content"] == attrs.content
      assert found["logicalKey"] == attrs.logical_key
    end)
  end

  test "parallel account delivery keeps ownership through committed deletes, cascades and rollback" do
    with_project(fn user, project ->
      {other_user, other_project} = create_project()
      clients = parallel_clients([{user, project}, {other_user, other_project}])

      try do
        {:ok, task} = Tasks.insert(project, %{title: "Owner A"})
        assert_parallel_delivery(clients, [{project.id, "task_created", task.id}])
        {:ok, other_task} = Tasks.insert(other_project, %{title: "Owner B"})
        assert_parallel_delivery(clients, [{other_project.id, "task_created", other_task.id}])

        {:ok, section} =
          TaskSections.insert(task, %{section_type: "context", content: "**通知** 🌍"})

        assert_parallel_delivery(clients, [{project.id, "section_created", section.id}])

        {:ok, other_section} =
          TaskSections.insert(other_task, %{section_type: "context", content: "Other owner"})

        assert_parallel_delivery(clients, [
          {other_project.id, "section_created", other_section.id}
        ])

        {:ok, workflow} = Workflows.insert(project, %{name: "Deleted workflow"})
        assert_parallel_delivery(clients, [{project.id, "workflow_created", workflow.id}])

        {:ok, artifact} =
          Artifacts.insert(user.id, project.id, %{filename: "report.md", body: "# Résumé 🌍"})

        assert_parallel_delivery(clients, [{project.id, "artifact_created", artifact.id}])

        {:ok, attachment} =
          ArtifactLinks.insert(user.id, project.id, artifact.id, %{
            subject_type: "project",
            subject_id: project.id
          })

        assert_parallel_delivery(clients, [{project.id, "artifact_link_created", attachment.id}])

        {:ok, notification} =
          Accounts.Notifications.publish(user.id, project.id, %{
            message: "**通知** 🌍",
            severity: "info"
          })

        assert_parallel_delivery(clients, [{project.id, "notification_created", notification.id}])

        assert {:error, :deliberate_rollback} =
                 Repo.transaction(fn ->
                   {:ok, _} = Tasks.insert(project, %{title: "Must never be delivered"})
                   {:ok, _} = TaskSections.delete(section)
                   Repo.rollback(:deliberate_rollback)
                 end)

        # A later committed change is the WAL processing barrier. Inbox equality
        # below rejects any event from the rolled-back insert or delete.
        {:ok, task} =
          Tasks.update(Task.update_changeset(task, %{title: "Committed after rollback"}))

        assert_parallel_delivery(clients, [{project.id, "task_updated", task.id}])
        assert Repo.get!(Sacrum.Repo.Schemas.TaskSection, section.id)

        {:ok, _} = Tasks.delete(other_task)

        assert_parallel_delivery(clients, [
          {other_project.id, "section_deleted", other_section.id},
          {other_project.id, "task_deleted", other_task.id}
        ])

        {:ok, _} = Accounts.Projects.delete(project)
        assert Repo.get(Sacrum.Repo.Schemas.Project, project.id) == nil

        assert_parallel_delivery(clients, [
          {project.id, "task_deleted", task.id},
          {project.id, "section_deleted", section.id},
          {project.id, "workflow_deleted", workflow.id},
          {project.id, "workflow_deleted", task.workflow_id},
          {project.id, "step_deleted", task.current_step_id},
          {project.id, "artifact_deleted", artifact.id},
          {project.id, "artifact_link_deleted", attachment.id},
          {project.id, "notification_deleted", notification.id}
        ])

        # Owner B remains connected and independent after A's project disappears.
        {:ok, survivor} = Tasks.insert(other_project, %{title: "B survives A's cascade"})
        assert_parallel_delivery(clients, [{other_project.id, "task_created", survivor.id}])
      after
        cleanup_user(other_user.id)
      end
    end)
  end

  test "transient deltas and committed snapshots share identical parallel client payloads" do
    with_project(fn user, project ->
      {other_user, other_project} = create_project()

      try do
        {:ok, task} = Tasks.insert(project, %{title: "Parallel stream"})

        {:ok, execution} =
          Sacrum.Repo.StepExecutions.insert(user.id, %{
            project_id: project.id,
            task_id: task.id,
            step_name: "Streaming"
          })

        :ok = subscribe_project(project.id)
        # Flush committed fixture changes before opening the client inboxes.
        assert_project_broadcast("step_execution_created", %{id: execution.id}, 1_000)
        clients = parallel_clients([{user, project}, {other_user, other_project}])

        ingest = fn event ->
          # Untrusted owner/project fields cannot change execution-derived scope.
          attrs =
            Map.merge(event, %{
              step_execution_id: execution.id,
              project_id: other_project.id,
              user_id: other_user.id
            })

          Accounts.SessionLogs.insert(user.id, attrs)
        end

        for {event_id, text} <- [{"parallel-delta-1", "Hé"}, {"parallel-delta-2", "llo 🌍"}] do
          delta = Sacrum.HarnessFixture.text(event_id, "delta", text)
          assert {:ok, log} = ingest.(delta)
          assert_parallel_delivery(clients, [{project.id, "session_log_created", log.id}])
          assert Repo.get(Sacrum.Repo.Schemas.SessionLog, log.id) == nil
        end

        snapshot =
          Sacrum.HarnessFixture.text("parallel-final", "snapshot", "Héllo 🌍", sequence: 3)

        assert {:ok, final} = ingest.(snapshot)
        assert Ingestion.flush(execution.id) == :flushed

        {:ok, snapshot_barrier} =
          Accounts.Notifications.publish(user.id, project.id, %{
            message: "Snapshot barrier",
            severity: "info"
          })

        assert_parallel_delivery(clients, [
          {project.id, "session_log_created", final.id},
          {project.id, "notification_created", snapshot_barrier.id}
        ])

        assert Repo.get!(Sacrum.Repo.Schemas.SessionLog, final.id).content == snapshot.content

        assert {:ok, repeated} = ingest.(snapshot)
        assert repeated.id == final.id
        assert {:ok, _} = ingest.(Sacrum.HarnessFixture.text("parallel-late", "delta", "!"))
        # A committed notification after the retries is a deterministic WAL barrier.
        {:ok, barrier} =
          Accounts.Notifications.publish(user.id, project.id, %{
            message: "Stream barrier",
            severity: "info"
          })

        assert_parallel_delivery(clients, [{project.id, "notification_created", barrier.id}])
        assert [%{id: final_id}] = SessionLogs.all(conditions: [step_execution_id: execution.id])
        assert final_id == final.id
      after
        cleanup_user(other_user.id)
      end
    end)
  end

  defp parallel_clients(owners) do
    for {user, project} <- owners,
        topic <- ["accounts:me", "accounts:me", "project:#{project.id}"] do
      :ok = subscribe_project(project.id)

      collector =
        start_supervised!(%{id: make_ref(), start: {Sacrum.ChannelCollector, :start_link, [[]]}})

      socket = socket(SacrumWeb.UserSocket, "parallel-cdc:#{user.id}", %{current_user: user})

      {:ok, _, joined} =
        Phoenix.ChannelTest.join(%{socket | transport_pid: collector}, topic, %{
          "user_id" => Ecto.UUID.generate()
        })

      %{project_id: project.id, topic: topic, socket: joined, collector: collector}
    end
  end

  defp assert_parallel_delivery(clients, emissions) do
    projects =
      for {project_id, event, id} <- emissions do
        topic = "project:#{project_id}"

        assert_receive %Phoenix.Socket.Broadcast{
                         topic: ^topic,
                         event: ^event,
                         payload: %{id: ^id} = payload
                       },
                       2_000

        {project_id, event, payload}
      end

    # Wait for the current WalEx projection batch and then each client channel.
    # This makes empty/duplicate inbox assertions deterministic without sleeps.
    :sys.get_state(Sacrum.Realtime.Cdc.Projector)
    Enum.each(clients, &:sys.get_state(&1.socket.channel_pid))

    for client <- clients do
      expected =
        for {project_id, event, payload} <- projects, project_id == client.project_id do
          payload =
            if client.topic == "accounts:me",
              do: Map.put(payload, :project_id, project_id),
              else: payload

          {event, payload}
        end

      actual = Enum.map(Sacrum.ChannelCollector.take(client.collector), &{&1.event, &1.payload})
      assert Enum.sort(actual) == Enum.sort(expected)
    end
  end

  defp committed_db(fun) do
    Sandbox.unboxed_run(Repo, fun)
  end

  defp run_graphql!(user, document) do
    assert {:ok, %{data: data}} =
             Absinthe.run(document, SacrumWeb.Graphql.Schema, context: %{current_user: user})

    data
  end

  defp with_project(fun) do
    committed_db(fn ->
      {user, project} = create_project()

      try do
        fun.(user, project)
      after
        cleanup_user(user.id)
      end
    end)
  end

  defp cdc_predecessor_schema do
    %{
      "type" => "object",
      "properties" => %{
        "route" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["result", "handoff"],
          "properties" => %{
            "result" => %{"type" => "string", "enum" => ["approved"]},
            "handoff" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["review"],
              "properties" => %{"review" => %{"type" => "string"}}
            }
          }
        }
      },
      "required" => ["route"],
      "additionalProperties" => false
    }
  end

  defp cdc_route_config(destination_id, rule_id \\ "approved") do
    %{
      "version" => 1,
      "match_policy" => "exactly_one",
      "rules" => [
        %{
          "id" => rule_id,
          "when" => %{
            "ref" => "previous_output.route.result",
            "op" => "eq",
            "value" => "approved"
          },
          "transition" => %{"type" => "intra_workflow", "step_id" => destination_id},
          "handoff" => cdc_route_handoff_template()
        }
      ],
      "default" => %{
        "transition" => %{"type" => "intra_workflow", "step_id" => destination_id},
        "handoff" => cdc_route_handoff_template()
      }
    }
  end

  defp commit_local_route(user, project) do
    {workflow, source, destination} = create_workflow_with_steps(user, project)

    {:ok, source} =
      WorkflowSteps.update(source, %{
        config: %{"output_schema" => cdc_predecessor_schema()}
      })

    {:ok, route} =
      WorkflowSteps.insert(
        workflow,
        workflow_step_attrs(%{
          name: "CDC local route",
          step_order: 3,
          step_type: "route",
          config: %{"route_config" => cdc_route_config(destination.id)}
        })
      )

    {:ok, _} =
      StepTransitions.insert(user.id, %{
        from_step_id: source.id,
        to_step_id: route.id,
        project_id: project.id
      })

    {:ok, _} =
      StepTransitions.insert(user.id, %{
        from_step_id: route.id,
        to_step_id: destination.id,
        project_id: project.id
      })

    {:ok, _} = Workflows.update(workflow, %{initial_step_id: source.id})

    task = create_task(project, "CDC local route task", %{workflow_id: workflow.id})
    {:ok, task} = Repo.update(Ecto.Changeset.change(task, current_step_id: route.id))
    {:ok, task_run} = TaskRuns.insert(user.id, project.id, task.id, %{status: :executing})
    source_handoff = %{"review" => "needed"}
    handoff = cdc_rendered_route_handoff(source_handoff)

    {:ok, source_execution} =
      Accounts.StepExecutions.insert(user.id, %{
        task_id: task.id,
        project_id: project.id,
        workflow_id: workflow.id,
        task_run_id: task_run.id,
        step_id: source.id,
        step_name: source.name,
        step_type: :llm_inference,
        status: "completed",
        output:
          Jason.encode!(%{"route" => %{"result" => "approved", "handoff" => source_handoff}})
      })

    {:ok, task_run} =
      task_run
      |> TaskRun.update_changeset(%{latest_step_execution_id: source_execution.id})
      |> Repo.update()

    {:ok, program} = RouteConfig.decode(route.config.route_config)

    data = %FSMData{
      user_id: user.id,
      project_id: project.id,
      task: task,
      task_run_id: task_run.id,
      workflow: workflow,
      steps: %{source.id => source, route.id => route, destination.id => destination},
      transitions: %{source.id => [route.id], route.id => [destination.id]}
    }

    {decision, _, _} = RouteStep.handle_deterministic_route_step(data, route, program)
    assert elem(decision, 0) in [:next_state, :stop]

    execution =
      Repo.get_by!(StepExecution,
        task_id: task.id,
        step_id: route.id,
        status: "completed"
      )

    %{
      destination: destination,
      execution: execution,
      handoff: handoff,
      source_handoff: source_handoff,
      source_execution: source_execution,
      task: task
    }
  end

  defp cdc_route_handoff_template do
    %{
      "review" => "{{ previous_output.route.handoff.review }}",
      "result" => "{{ previous_output.route.result }}",
      "visit" => "{{ execution.step_visit_count }}"
    }
  end

  defp cdc_rendered_route_handoff(source_handoff) do
    %{
      "review" => source_handoff["review"],
      "result" => "approved",
      "visit" => 1
    }
  end

  defp create_workflow_with_steps(user, project) do
    suffix = System.unique_integer([:positive])

    {:ok, workflow} =
      Workflows.insert(project, %{
        name: "CDC support workflow #{suffix}",
        display_order: 10
      })

    {:ok, first_step} =
      WorkflowSteps.insert(
        workflow,
        workflow_step_attrs(%{
          name: "CDC support first #{suffix}",
          step_order: 1,
          step_type: "llm_inference"
        })
      )

    {:ok, second_step} =
      WorkflowSteps.insert(
        workflow,
        workflow_step_attrs(%{
          name: "CDC support second #{suffix}",
          step_order: 2,
          step_type: "llm_inference"
        })
      )

    {:ok, workflow} = Workflows.update(workflow, %{initial_step_id: first_step.id})

    workflow = Map.put(workflow, :user_id, user.id)
    {workflow, Repo.preload(first_step, :workflow), Repo.preload(second_step, :workflow)}
  end

  defp create_task(project, title, attrs) do
    {:ok, task} =
      project
      |> Tasks.insert(Map.put(attrs, :title, title))

    assign_workspace(task, project.user_id)
  end

  defp artifact_metadata(presentation) do
    %{
      "version" => 1,
      "content_kind" => "conversation",
      "format" => "jsonl",
      "origin" => "codex",
      "presentation" => presentation,
      "extensions" => %{"provider" => "openai"}
    }
  end

  defp create_project do
    suffix = System.unique_integer([:positive])

    {:ok, user} =
      Users.insert(%{
        email: "real-cdc-#{suffix}@example.com",
        username: "real_cdc_#{suffix}",
        password: "password123"
      })

    {:ok, project} = Projects.insert(user, %{name: "Real CDC #{suffix}"})

    drain_project_broadcasts()

    {user, project}
  end

  defp drain_project_broadcasts do
    receive do
      %Phoenix.Socket.Broadcast{} -> drain_project_broadcasts()
    after
      0 -> :ok
    end
  end

  defp cleanup_user(user_id) do
    user_id
    |> project_ids_for_user()
    |> Enum.each(&cleanup_project/1)

    Repo.query!("DELETE FROM users WHERE id = $1", [uuid_param(user_id)])
  end

  defp cleanup_committed_cdc_rows do
    %{rows: rows} =
      Repo.query!("SELECT id FROM users WHERE email LIKE 'real-cdc-%@example.com'", [])

    rows
    |> List.flatten()
    |> Enum.each(&cleanup_user/1)
  end

  defp project_ids_for_user(user_id) do
    %{rows: rows} =
      Repo.query!("SELECT id FROM projects WHERE user_id = $1", [uuid_param(user_id)])

    List.flatten(rows)
  end

  defp cleanup_project(project_id) do
    project_id = uuid_param(project_id)

    Repo.query!(
      """
      UPDATE task_runs
      SET latest_step_execution_id = NULL,
          triggered_by_step_execution_id = NULL
      WHERE project_id = $1
      """,
      [project_id]
    )

    Repo.query!("UPDATE step_executions SET task_run_id = NULL WHERE project_id = $1", [
      project_id
    ])

    for table <- [
          "session_logs",
          "code_refs",
          "task_sections",
          "task_dependencies",
          "step_transitions",
          "workflow_transitions",
          "task_runs",
          "step_executions",
          "tasks",
          "workflow_steps",
          "workflows"
        ] do
      Repo.query!("DELETE FROM #{table} WHERE project_id = $1", [project_id])
    end

    Repo.query!("DELETE FROM projects WHERE id = $1", [project_id])
  end

  defp uuid_param(<<_::128>> = id), do: id

  defp uuid_param(id) do
    {:ok, uuid} = Ecto.UUID.dump(id)
    uuid
  end
end
