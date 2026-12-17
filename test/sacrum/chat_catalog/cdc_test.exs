defmodule Sacrum.ChatCatalog.CdcTest do
  use Sacrum.DataCase, async: true
  alias Sacrum.Accounts.{ChatCatalog, Projects}
  alias Sacrum.Realtime.Cdc.Projector
  alias Sacrum.Repo.Schemas.ChatCatalogEntry

  test "committed CDC row projects exact safe payload only to source owner and project" do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sacrum.Repo.Users.insert(%{
        email: "cdc-chat#{n}@example.com",
        username: "cdcchat#{n}",
        password: "password123"
      })

    {:ok, project} = Projects.insert(user.id, %{name: "CDC"})
    machine = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(user.id, machine)

    pr_metadata = %{
      "title" => "Title",
      "pr_host" => "github.com",
      "pr_owner" => "CamonZ",
      "pr_repo" => "sacrum",
      "pr_number" => 267
    }

    {:ok, %{entry: entry}} =
      ChatCatalog.put(user.id, project.id, machine, "chat", 0, Ecto.UUID.generate(), %{
        "metadata" => pr_metadata,
        "status" => "working"
      })

    SacrumWeb.Endpoint.subscribe("project:#{project.id}")
    SacrumWeb.Endpoint.subscribe("account:#{user.id}")
    SacrumWeb.Endpoint.subscribe("account:#{Ecto.UUID.generate()}")
    record = Map.from_struct(entry)

    event = %WalEx.Event{
      source: %{table: "chat_catalog_entries"},
      type: :insert,
      new_record: record
    }

    assert {:ok, [%{event: "chat_catalog_created"}]} = Projector.project_events(event)

    assert_receive %Phoenix.Socket.Broadcast{
      topic: project_topic,
      event: "chat_catalog_created",
      payload: payload
    }

    assert project_topic == "project:#{project.id}"
    assert payload.installation_id == machine
    assert payload.chat_id == "chat"
    assert payload.status == "working"
    assert payload.payload["status"] == "working"
    assert payload.payload["metadata"] == pr_metadata
    refute Map.has_key?(payload, :user_id)

    assert_receive %Phoenix.Socket.Broadcast{
      topic: owner_topic,
      event: "chat_catalog_created",
      payload: ^payload
    }

    assert owner_topic == "account:#{user.id}"
    refute_receive %Phoenix.Socket.Broadcast{}
  end

  test "a committed project change notifies the source with chat_catalog_moved and the destination with the replacement" do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sacrum.Repo.Users.insert(%{
        email: "cdc-move#{n}@example.com",
        username: "cdcmove#{n}",
        password: "password123"
      })

    {:ok, source} = Projects.insert(user.id, %{name: "CDC source"})
    {:ok, destination} = Projects.insert(user.id, %{name: "CDC destination"})
    machine = Ecto.UUID.generate()
    {:ok, _} = ChatCatalog.register(user.id, machine)

    {:ok, %{entry: entry}} =
      ChatCatalog.put(user.id, source.id, machine, "chat", 0, Ecto.UUID.generate(), %{
        "metadata" => %{"title" => "Moving"}
      })

    {:ok, %{entries: [moved]}} =
      ChatCatalog.move(
        user.id,
        machine,
        "chat",
        source.id,
        destination.id,
        1,
        Ecto.UUID.generate()
      )

    for topic <- ["project:#{source.id}", "project:#{destination.id}", "account:#{user.id}"],
        do: SacrumWeb.Endpoint.subscribe(topic)

    updates = [
      %{project_id: %{old_value: source.id, new_value: destination.id}},
      %{},
      %{revision: %{old_value: 1, new_value: 2}}
    ]

    for changes <- updates do
      old_record = if changes == %{}, do: Map.from_struct(entry)

      event = %WalEx.Event{
        source: %{table: "chat_catalog_entries"},
        type: :update,
        new_record: Map.from_struct(moved),
        old_record: old_record,
        changes: changes
      }

      assert {:ok, [%{event: "chat_catalog_updated"} | moves]} = Projector.project_events(event)
      moved? = changes == %{} or Map.has_key?(changes, :project_id)

      assert moves ==
               if(moved?,
                 do: [%{event: "chat_catalog_moved", project_id: source.id, status: :dispatched}],
                 else: []
               )

      destination_topic = "project:#{destination.id}"
      source_topic = "project:#{source.id}"

      assert_receive %Phoenix.Socket.Broadcast{
        topic: ^destination_topic,
        event: "chat_catalog_updated",
        payload: updated
      }

      assert updated.project_id == destination.id
      assert updated.revision == moved.revision
      assert updated.payload == ChatCatalogEntry.payload(moved)

      if moved? do
        assert_receive %Phoenix.Socket.Broadcast{
          topic: ^source_topic,
          event: "chat_catalog_moved",
          payload: notice
        }

        assert Map.drop(notice, [:project_id, :destination_project_id]) ==
                 Map.delete(updated, :project_id)

        assert {notice.project_id, notice.destination_project_id} == {source.id, destination.id}
        assert_receive %Phoenix.Socket.Broadcast{event: "chat_catalog_moved", payload: ^notice}
      end

      assert_receive %Phoenix.Socket.Broadcast{event: "chat_catalog_updated", payload: ^updated}
      refute_receive %Phoenix.Socket.Broadcast{}
    end
  end
end
