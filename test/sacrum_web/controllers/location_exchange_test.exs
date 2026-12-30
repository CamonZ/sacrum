defmodule SacrumWeb.LocationExchangeTest do
  use SacrumWeb.ConnCase, async: false

  alias Sacrum.Accounts.{ChatCatalog, Daemons, Projects, Tasks}
  alias Sacrum.Repo
  alias Sacrum.Repo.Schemas.ChatCatalogEntry

  setup do
    user = create_user()
    {:ok, daemon, token} = Daemons.create(user.id)
    %{owner: user.id, daemon: daemon, token: token, location: Ecto.UUID.generate()}
  end

  defp exchange(daemon, token, extra, status \\ 200) do
    body = Map.merge(%{daemon_id: daemon.id, bootstrap_token: token}, extra)
    build_conn() |> post("/api/daemon/exchange", body) |> json_response(status)
  end

  defp legacy(daemon, token) do
    result = exchange(daemon, token, %{})
    refute Map.has_key?(result, "location_id")

    refreshed =
      build_conn()
      |> post("/api/daemon/refresh", %{
        daemon_id: daemon.id,
        refresh_token: result["refresh_token"]
      })
      |> json_response(200)

    refute Map.has_key?(refreshed, "location_id")
    assert {:ok, _} = Repo.Daemons.authenticate_access(daemon.id, refreshed["access_token"])
  end

  test "an authenticated claim is immutable and scoped to the owner", c do
    opt = %{location_id: c.location}
    exchange(c.daemon, c.token, %{hostname: "core"}, 400)
    exchange(c.daemon, c.token, %{location_id: "bad"}, 400)
    exchange(c.daemon, "wrong", opt, 401)
    assert is_nil(Repo.reload!(c.daemon).location_id)
    assert exchange(c.daemon, c.token, opt)["location_id"] == c.location
    exchange(c.daemon, c.token, opt, 401)

    {:ok, second, token} = Daemons.create(c.owner)
    exchange(second, token, opt, 401)
    assert is_nil(Repo.reload!(second).location_id)
    legacy(second, token)

    other = create_user(%{email: "other@example.com", username: "other"})
    {:ok, another, proof} = Daemons.create(other.id)
    assert exchange(another, proof, opt)["location_id"] == c.location
    assert {:ok, _, rotated} = Daemons.rotate(c.owner, c.daemon.id)
    exchange(c.daemon, rotated, %{location_id: Ecto.UUID.generate()}, 401)
    assert exchange(c.daemon, rotated, opt)["location_id"] == c.location
  end

  test "adoption and legacy rollback preserve different installation and workspace keys", c do
    legacy(c.daemon, c.token)
    {:ok, installation} = ChatCatalog.register(c.owner, c.location)
    assert is_nil(installation.location_id)
    refute installation.id == c.daemon.id
    {:ok, project} = Projects.insert(c.owner, %{name: "Legacy"})

    {:ok, _} =
      ChatCatalog.put(c.owner, project.id, installation.id, "old", 0, Ecto.UUID.generate(), %{})

    chat = Repo.get_by!(ChatCatalogEntry, installation_id: installation.id)

    {:ok, task} =
      Tasks.insert(c.owner, project.id, %{
        title: "Placed",
        level: "ticket",
        workspace: %{daemon_id: c.daemon.id, worktree_path: "/legacy"}
      })

    assert task.workspace_daemon_id == c.daemon.id

    {:ok, _, proof} = Daemons.rotate(c.owner, c.daemon.id)
    assert exchange(c.daemon, proof, %{location_id: installation.id})["daemon_id"] == c.daemon.id
    {:ok, _, rollback} = Daemons.rotate(c.owner, c.daemon.id)
    legacy(c.daemon, rollback)
    {:ok, retained} = ChatCatalog.register(c.owner, c.location)
    assert retained.location_id == installation.id
    assert Repo.reload!(c.daemon).location_id == installation.id
    assert Repo.reload!(chat) == chat
    assert Repo.reload!(task).workspace == task.workspace
  end
end
