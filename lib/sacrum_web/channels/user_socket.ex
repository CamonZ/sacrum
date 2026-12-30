defmodule SacrumWeb.UserSocket do
  use Phoenix.Socket

  alias Sacrum.Auth
  alias Sacrum.Repo.Daemons

  channel "accounts:me", SacrumWeb.AccountChannel
  channel "project:*", SacrumWeb.ProjectChannel
  channel "daemon:*", SacrumWeb.DaemonChannel
  channel "workspace_read:*", SacrumWeb.WorkspaceReadChannel

  @impl true
  def connect(
        %{"daemon_id" => daemon_id, "access_token" => token} = params,
        socket,
        _connect_info
      )
      when not is_map_key(params, "token") do
    case Daemons.authenticate_access(daemon_id, token) do
      {:ok, %{daemon: daemon, credential: credential}} ->
        principal = %{
          type: :daemon,
          daemon_id: daemon.id,
          user_id: daemon.user_id,
          credential_id: credential.id
        }

        {:ok, assign(socket, :principal, principal)}

      {:error, _} ->
        :error
    end
  end

  def connect(%{"token" => token} = params, socket, _connect_info)
      when not is_map_key(params, "daemon_id") and not is_map_key(params, "access_token") do
    case Auth.verify_api_token(token) do
      {:ok, api_token} ->
        {:ok, assign(socket, current_user: api_token.user, api_token_id: api_token.id)}

      {:error, _reason} ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(%{assigns: %{principal: %{type: :daemon} = principal}}),
    do: "daemon_socket:#{principal.daemon_id}:#{principal.credential_id}"

  def id(socket), do: user_socket_id(socket.assigns.current_user.id)

  @doc """
  Disconnects every user socket of `user_id`. Clients reconnect and refetch
  their snapshots, which is how a CDC gap is recovered.
  """
  @spec disconnect(String.t()) :: :ok | {:error, term()}
  def disconnect(user_id) do
    SacrumWeb.Endpoint.broadcast(user_socket_id(user_id), "disconnect", %{})
  end

  defp user_socket_id(user_id), do: "user_socket:#{user_id}"
end
