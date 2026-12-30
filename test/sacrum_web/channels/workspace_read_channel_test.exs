defmodule SacrumWeb.WorkspaceReadChannelTest do
  use Sacrum.DataCase, async: false
  import Phoenix.ChannelTest
  alias Sacrum.Accounts
  alias Sacrum.Auth
  alias SacrumWeb.UserSocket
  @endpoint SacrumWeb.Endpoint

  setup do
    Process.flag(:trap_exit, true)
    configure(:workspace_reads, true)

    {:ok, user} =
      Repo.Users.insert(%{
        email: "reads@example.com",
        username: "reader",
        password: "password123"
      })

    {:ok, token, api_token} = Auth.create_api_token(user, %{name: "reads"})
    {:ok, socket} = connect(UserSocket, %{"token" => token})
    {:ok, project} = Accounts.Projects.insert(user.id, %{name: "Reads"})
    {daemon, access} = enroll(user)
    {:ok, _} = Accounts.ProjectLocations.set(user.id, project.id, daemon.location_id, true)

    {:ok, task} =
      Accounts.Tasks.insert(user.id, project.id, %{
        title: "Read",
        workspace: %{daemon_id: daemon.id, worktree_path: "/private"}
      })

    params = %{
      "version" => 1,
      "task_id" => task.id,
      "project_id" => project.id,
      "location_id" => daemon.location_id,
      "operation" => "changes"
    }

    %{
      api_token: api_token,
      socket: socket,
      user: user,
      daemon: daemon,
      access: access,
      params: params
    }
  end

  defp configure(key, value) do
    old = Application.fetch_env(:sacrum, key)
    Application.put_env(:sacrum, key, value)

    on_exit(fn ->
      case old do
        {:ok, old} -> Application.put_env(:sacrum, key, old)
        :error -> Application.delete_env(:sacrum, key)
      end
    end)
  end

  defp enroll(user) do
    {:ok, daemon, secret} = Accounts.Daemons.create(user.id)

    {:ok, daemon, %{access_token: access}} =
      Accounts.Daemons.exchange_bootstrap(daemon.id, secret, location_id: Ecto.UUID.generate())

    {daemon, access}
  end

  defp join_peer(c, opts \\ %{"workspace_read_version" => 1}) do
    {:ok, socket} = connect(UserSocket, %{"daemon_id" => c.daemon.id, "access_token" => c.access})
    {:ok, _, peer} = subscribe_and_join(socket, "daemon:#{c.daemon.id}", opts)
    peer
  end

  defp read(c, overrides \\ %{}) do
    {:ok, _, reader} = subscribe_and_join(c.socket, "workspace_read:" <> Ecto.UUID.generate())
    {reader, push(reader, "read", Map.merge(c.params, overrides))}
  end

  defp result(peer, id) do
    push(peer, "workspace_read_result", %{
      "version" => 1,
      "request_id" => id,
      "data" => %{"id" => id}
    })
  end

  test "concurrent operations reject a different session and duplicate replies", c do
    peer = join_peer(c)
    {other, access} = enroll(c.user)
    wrong = join_peer(%{c | daemon: other, access: access})
    {_, first} = read(c)
    assert_push "workspace_read", %{request_id: a, operation: "changes"} = scope
    assert scope.daemon_id == c.daemon.id
    refute Map.has_key?(scope, :worktree_path)
    {_, second} = read(c, %{"operation" => "conversation"})
    assert_push "workspace_read", %{request_id: b, operation: "conversation"}
    refute a == b
    bad = result(wrong, a)
    assert_reply bad, :error
    result(peer, b)
    assert_reply second, :ok, %{data: %{"id" => ^b}}
    result(peer, a)
    assert_reply first, :ok, %{data: %{"id" => ^a}}
    late = result(peer, a)
    assert_reply late, :error
  end

  test "offline owner never falls back, legacy owner is silent", c do
    {other, access} = enroll(c.user)
    join_peer(%{c | daemon: other, access: access})
    {_, offline} = read(c)
    assert_reply offline, :error
    join_peer(c, %{})
    {_, legacy} = read(c)
    assert_reply legacy, :error
    refute_push "workspace_read", _
  end

  test "rejects arbitrary input and revoked membership even at reply", c do
    peer = join_peer(c)

    for extra <- [
          %{"path" => ".."},
          %{"operation" => "shell"},
          %{"version" => 2},
          %{"location_id" => Ecto.UUID.generate()}
        ] do
      {_, ref} = read(c, extra)
      assert_reply ref, :error
    end

    refute_push "workspace_read", _
    {_, ref} = read(c)
    assert_push "workspace_read", %{request_id: id}

    {:ok, _} =
      Accounts.ProjectLocations.set(
        c.user.id,
        c.params["project_id"],
        c.daemon.location_id,
        false
      )

    result(peer, id)
    assert_reply ref, :error, %{reason: "unavailable"}
  end

  test "leave and deactivation cancel pending work and discard late replies", c do
    peer = join_peer(c)
    {reader, _} = read(c)
    assert_push "workspace_read", %{request_id: a}
    leave(reader)
    assert_push "workspace_read_cancel", %{request_id: ^a}
    {_, ref} = read(c)
    assert_push "workspace_read", %{request_id: b}
    Application.put_env(:sacrum, :workspace_reads, false)
    assert_reply ref, :error, _, 1500
    assert_push "workspace_read_cancel", %{request_id: ^b}
    late = result(peer, b)
    assert_reply late, :error
    {_, disabled} = read(c)
    assert_reply disabled, :error
    refute_push "workspace_read", _
  end

  test "timeout cancels only the outstanding request", c do
    configure(:workspace_read_timeout_ms, 200)
    join_peer(c)
    {_, ref} = read(c)
    assert_push "workspace_read", %{request_id: id}
    assert_reply ref, :error, %{reason: "timeout"}, 1000
    assert_push "workspace_read_cancel", %{request_id: ^id}
  end

  test "a revoked user token cannot collect or start a read", c do
    peer = join_peer(c)
    {_, ref} = read(c)
    assert_push "workspace_read", %{request_id: id}
    Repo.delete!(c.api_token)
    result(peer, id)
    assert_reply ref, :error
    {_, denied} = read(c)
    assert_reply denied, :error
    refute_push "workspace_read", _
  end

  test "disconnect fails pending reads without replay on reconnect", c do
    peer = join_peer(c)
    {_, ref} = read(c)
    assert_push "workspace_read", %{request_id: id}
    leave(peer)
    assert_reply ref, :error
    replacement = join_peer(c)
    late = result(replacement, id)
    assert_reply late, :error
    refute_push "workspace_read", _
  end
end
