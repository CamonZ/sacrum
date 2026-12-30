defmodule SacrumWeb.WorkspaceReadChannel do
  @moduledoc "One read per user channel. Leaving cancels the monitored request."
  use Phoenix.Channel
  alias Sacrum.Accounts.WorkspaceReads

  @impl true
  def join("workspace_read:" <> nonce, _, %{assigns: %{current_user: _}} = socket)
      when nonce != "",
      do: {:ok, socket}

  def join(_, _, _), do: {:error, %{reason: "forbidden"}}

  @impl true
  def handle_in("read", params, %{assigns: assigns} = socket)
      when not is_map_key(assigns, :read) and not is_nil(socket.ref) do
    with {:ok, read} <- WorkspaceReads.resolve(assigns, params),
         :ok <- WorkspaceReads.status(read) do
      Process.monitor(read.pid)
      send(read.pid, {:workspace_read, self(), read})
      schedule(read)
      {:noreply, assign(socket, read: read, response: socket_ref(socket))}
    else
      _ -> {:reply, {:error, %{reason: "unavailable"}}, socket}
    end
  end

  def handle_in(_, _, socket), do: {:reply, {:error, %{reason: "invalid_request"}}, socket}

  @impl true
  def handle_info(:check_read, socket) do
    read = socket.assigns.read

    case WorkspaceReads.status(read) do
      :ok ->
        schedule(read)
        {:noreply, socket}

      reason ->
        finish(socket, reason)
    end
  end

  def handle_info({:DOWN, _, :process, _, _}, socket), do: finish(socket, :unavailable)

  def handle_info(
        {:workspace_result, id, result},
        %{assigns: %{read: %{scope: %{request_id: id}}}} = socket
      ) do
    case WorkspaceReads.status(socket.assigns.read) do
      :ok -> finish(socket, result)
      reason -> finish(socket, reason)
    end
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp schedule(read) do
    delay = min(500, max(0, read.deadline - System.monotonic_time(:millisecond)))
    Process.send_after(self(), :check_read, delay)
  end

  defp finish(socket, result) do
    response =
      case result do
        {:ok, data} -> {:ok, %{data: data}}
        reason -> {:error, %{reason: Atom.to_string(reason)}}
      end

    reply(socket.assigns.response, response)
    {:stop, :normal, socket}
  end
end
