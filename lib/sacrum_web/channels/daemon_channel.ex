defmodule SacrumWeb.DaemonChannel do
  @moduledoc """
  Standalone daemon registration channel.

  Join order closes the revalidation-to-registration race:

  1. authorize against durable credential state,
  2. claim the Registry registration (process-owned),
  3. re-revalidate after registration.

  A lifecycle mutation (deletion/rotation) committing at any point is
  therefore caught: before (1) rejects, between (1) and (2) is caught by (3)
  which releases the fresh registration, and after (2) is delivered through
  `Sacrum.DaemonConnectionRegistry.invalidate_sessions/1` or the bounded
  periodic recheck. Reconnects and restarts always re-derive authorization
  from the database.
  """

  use Phoenix.Channel

  alias Sacrum.Accounts.{CheckoutInventories, ProjectLocations, Projects, WorkspaceReads}
  alias Sacrum.{CapabilityEvidence, DaemonHealth, InferenceEvidence, RevisionEvidence}
  alias Sacrum.Orchestrator.ExecutionPool
  alias Sacrum.Realtime.CommandBroadcaster
  alias Sacrum.Repo.Daemons, as: DaemonsRepo
  alias Sacrum.Repo.Schemas.DaemonReport
  alias Sacrum.Repo.StepExecutions
  alias Sacrum.Tasks.Placement
  alias SacrumWeb.AccountChannel

  @location_events ~w(project_locations checkout_report inventory_open checkout_inventory)
  @revalidate_interval :daemon_session_revalidate_interval_ms

  @spec join(String.t(), map(), Phoenix.Socket.t()) ::
          {:ok, Phoenix.Socket.t()} | {:error, map()}
  @impl true
  def join(
        "daemon:" <> daemon_id,
        params,
        %{assigns: %{principal: %{type: :daemon} = principal}} = socket
      ) do
    with true <- daemon_id == principal.daemon_id,
         {:ok, daemon, credential} <-
           DaemonsRepo.revalidate_access(daemon_id, principal.credential_id) do
      register(socket, daemon, credential.id, params)
    else
      false -> {:error, %{reason: "identity_mismatch"}}
      {:error, _} -> {:error, %{reason: "invalid_credentials"}}
    end
  end

  def join(
        "daemon:" <> daemon_id,
        %{"access_token" => token} = params,
        %{assigns: %{current_user: user}} = socket
      ) do
    with {:ok, %{daemon: daemon, credential: credential}} <-
           DaemonsRepo.authenticate_access(daemon_id, token),
         true <- daemon.user_id == user.id do
      register(socket, daemon, credential.id, params)
    else
      false -> {:error, %{reason: "identity_mismatch"}}
      {:error, _} -> {:error, %{reason: "invalid_credentials"}}
    end
  end

  def join(_, _, _), do: {:error, %{reason: "invalid_registration"}}

  @doc "Standalone registration grants no execution/reporting authority."
  @spec handle_in(String.t(), term(), Phoenix.Socket.t()) ::
          {:reply, {:error, map()}, Phoenix.Socket.t()}
          | {:stop, :shutdown, Phoenix.Socket.t()}
  @impl true
  def handle_in(event, payload, socket) when event in ["report", "heartbeat"] do
    case process_report(socket, event, payload) do
      {:ok, telemetry} ->
        {:reply, {:ok, acknowledgement(telemetry, payload)}, retry_deferred(socket)}

      {:error, :invalid_report} ->
        {:reply, {:error, %{reason: "invalid_report"}}, socket}

      {:error, {:unknown_projects, ids}} ->
        {:reply, {:error, %{reason: "unknown_project", project_ids: ids}}, socket}

      {:error, :invalid_credentials} ->
        {:stop, :shutdown, socket}
    end
  end

  @impl true
  def handle_in(event, payload, socket) when event in @location_events do
    case DaemonsRepo.revalidate_access(socket.assigns.daemon_id, socket.assigns.credential_id) do
      {:ok, daemon, _} ->
        result = reconcile(event, payload, daemon)

        socket =
          if match?({:ok, _}, result) and event in ["checkout_report", "checkout_inventory"],
            do: retry_deferred(socket),
            else: socket

        {:reply, result, socket}

      {:error, _} ->
        {:stop, :shutdown, socket}
    end
  end

  def handle_in(
        "workspace_read_result",
        %{"version" => 1, "request_id" => id, "data" => data},
        socket
      )
      when is_map(data) do
    case Map.pop(socket.assigns.reads, id) do
      {nil, _} ->
        {:reply, {:error, %{reason: "unknown_request"}}, socket}

      {{reader, monitor}, remaining} ->
        Process.demonitor(monitor, [:flush])
        send(reader, {:workspace_result, id, {:ok, data}})
        {:reply, {:ok, %{}}, assign(socket, :reads, remaining)}
    end
  end

  def handle_in(_event, _payload, socket) do
    case revalidate(socket) do
      :ok -> {:reply, {:error, %{reason: "unsupported_operation"}}, socket}
      :invalid -> {:stop, :shutdown, socket}
    end
  end

  @impl true
  def handle_info(:recover_dispatch, socket) do
    case revalidate(socket) do
      :ok ->
        {:noreply, recover(socket, :all)}

      :invalid ->
        {:stop, :shutdown, socket}
    end
  end

  def handle_info(:daemon_credentials_invalidated, socket) do
    case revalidate(socket) do
      :ok -> {:noreply, socket}
      :invalid -> {:stop, :shutdown, socket}
    end
  end

  def handle_info(:revalidate_daemon_session, socket) do
    case revalidate(socket) do
      :ok -> {:noreply, schedule_revalidation(socket)}
      :invalid -> {:stop, :shutdown, socket}
    end
  end

  def handle_info({:workspace_read, reader, read}, socket) do
    id = read.scope.request_id

    if socket.assigns.reads_v1 and read.pid == self() and Process.alive?(reader) and
         WorkspaceReads.status(read) == :ok do
      monitor = Process.monitor(reader, tag: {:read_down, id})
      push(socket, "workspace_read", read.scope)
      {:noreply, assign(socket, :reads, Map.put(socket.assigns.reads, id, {reader, monitor}))}
    else
      send(reader, {:workspace_result, id, :unavailable})
      {:noreply, socket}
    end
  end

  def handle_info({{:read_down, id}, monitor, :process, reader, _}, socket) do
    case Map.pop(socket.assigns.reads, id) do
      {{^reader, ^monitor}, remaining} ->
        push(socket, "workspace_read_cancel", %{version: 1, request_id: id})
        {:noreply, assign(socket, :reads, remaining)}

      _ ->
        {:noreply, socket}
    end
  end

  @spec terminate(term(), Phoenix.Socket.t()) :: :ok
  @impl true
  def terminate(_reason, socket) do
    if socket.assigns[:daemon_registered],
      do: Sacrum.DaemonConnectionRegistry.unregister(socket.assigns.daemon_id)

    :ok
  end

  defp register(socket, daemon, credential_id, params) do
    case Sacrum.DaemonConnectionRegistry.register(daemon.id, %{
           user_id: daemon.user_id,
           credential_id: credential_id,
           metrics: nil,
           reports_inference: params["inference_version"] == InferenceEvidence.version()
         }) do
      :ok ->
        socket =
          assign(socket,
            daemon: daemon,
            daemon_id: daemon.id,
            user_id: daemon.user_id,
            credential_id: credential_id,
            daemon_registered: true,
            reads: %{},
            reads_v1: match?(%{"workspace_read_version" => 1}, params)
          )

        case revalidate(socket) do
          :ok ->
            send(self(), :recover_dispatch)
            {:ok, schedule_revalidation(socket)}

          :invalid ->
            Sacrum.DaemonConnectionRegistry.unregister(daemon.id)
            {:error, %{reason: "invalid_credentials"}}
        end

      {:error, :already_connected} ->
        {:error, %{reason: "already_connected"}}
    end
  end

  defp retry_deferred(%{assigns: %{deferred: [_ | _] = ids}} = socket), do: recover(socket, ids)
  defp retry_deferred(socket), do: socket

  defp recover(socket, ids) do
    daemon_id = socket.assigns.daemon_id
    pending = StepExecutions.pending_run_steps(socket.assigns.user_id, daemon_id)

    deferred =
      for command <- pending,
          ids == :all or command.execution.id in ids,
          {:error, _} <- [recover_command(command, daemon_id)],
          do: command.execution.id

    assign(socket, :deferred, deferred)
  end

  defp recover_command(command, daemon_id) do
    with {:ok, _} <- Placement.delivery_daemon(command, daemon_id) do
      CommandBroadcaster.broadcast_run_step(command, daemon_id)
    end
  end

  defp reconcile("project_locations", payload, daemon) when payload == %{},
    do: {:ok, %{locations: ProjectLocations.desired(daemon)}}

  defp reconcile("checkout_report", payload, daemon) do
    case ProjectLocations.report(daemon, payload) do
      {:ok, row} -> {:ok, %{sequence: row.sequence}}
      {:error, :stale} -> {:error, %{reason: "stale_report"}}
      _ -> {:error, %{reason: "invalid_report"}}
    end
  end

  defp reconcile("inventory_open", payload, daemon) when payload == %{} do
    case CheckoutInventories.open(daemon) do
      {:ok, inventory} ->
        {:ok,
         %{
           version: 1,
           versions: CheckoutInventories.versions(),
           generation: inventory.generation,
           sequence: inventory.sequence
         }}

      {:error, :location_unbound} ->
        {:error, %{reason: "location_unbound"}}

      {:error, _} ->
        {:error, %{reason: "inventory_unavailable"}}
    end
  end

  defp reconcile("checkout_inventory", payload, daemon) do
    case CheckoutInventories.report(daemon, payload) do
      {:ok, accepted} ->
        {:ok, accepted}

      {:error, {:unknown_projects, ids}} ->
        {:error, %{reason: "unknown_project", project_ids: ids}}

      {:error, {:unknown_repositories, ids}} ->
        {:error, %{reason: "unknown_repository", repository_ids: ids}}

      {:error, :stale} ->
        {:error, %{reason: "stale_report"}}

      {:error, reason} ->
        {:error, %{reason: Atom.to_string(reason)}}
    end
  end

  defp reconcile(_, _, _), do: {:error, %{reason: "invalid_report"}}

  defp revalidate(%{assigns: %{daemon_id: daemon_id, credential_id: credential_id}}) do
    case DaemonsRepo.revalidate_access(daemon_id, credential_id) do
      {:ok, _daemon, _credential} -> :ok
      {:error, _} -> :invalid
    end
  end

  defp revalidate(_socket), do: :invalid

  defp process_report(_socket, "report", payload) when payload == %{},
    do: {:error, :invalid_report}

  defp process_report(socket, event, payload) do
    with :ok <- revalidate_report_session(socket),
         {:ok, report} <- DaemonReport.parse(payload),
         :ok <- report_identity_matches?(report, socket.assigns.daemon_id),
         :ok <- owned_evidence(report, socket.assigns.user_id),
         {:ok, metrics} <- update_metrics(socket, event, report) do
      {:ok, metrics}
    else
      {:error, :invalid_report} -> {:error, :invalid_report}
      {:error, :invalid_credentials} -> {:error, :invalid_credentials}
      {:error, {:unknown_projects, _}} = error -> error
    end
  end

  # Acknowledges evidence by version, so a daemon can tell that an older server ignored it.
  defp acknowledgement(telemetry, payload) do
    reply = %{accepted: true, report_version: telemetry.report_version}

    reply =
      if payload["evidence"],
        do: Map.put(reply, :evidence_version, CapabilityEvidence.version()),
        else: reply

    reply =
      if payload["inference"],
        do: Map.put(reply, :inference_version, InferenceEvidence.version()),
        else: reply

    if payload["revisions"],
      do: Map.put(reply, :revisions_version, RevisionEvidence.version()),
      else: reply
  end

  defp owned_evidence(report, user_id) do
    project_ids =
      Enum.flat_map([report.evidence, report.revisions], &CapabilityEvidence.project_ids/1)

    case Projects.unknown_ids(user_id, Enum.uniq(project_ids)) do
      [] -> :ok
      ids -> {:error, {:unknown_projects, ids}}
    end
  end

  defp revalidate_report_session(socket) do
    case revalidate(socket) do
      :ok -> :ok
      :invalid -> {:error, :invalid_credentials}
    end
  end

  defp report_identity_matches?(%{daemon_id: nil}, _daemon_id), do: :ok

  defp report_identity_matches?(%{daemon_id: daemon_id}, daemon_id), do: :ok

  defp report_identity_matches?(_report, _daemon_id), do: {:error, :invalid_report}

  defp update_metrics(socket, event, report) do
    now = DateTime.utc_now()
    daemon_id = socket.assigns.daemon_id
    previous = Sacrum.DaemonConnectionRegistry.metrics(daemon_id)

    metrics = DaemonReport.merge_metrics(report, previous, event == "heartbeat", now)
    metrics = Map.merge(metrics, DaemonHealth.derive(socket.assigns.daemon, metrics, now))
    :ok = Sacrum.DaemonConnectionRegistry.update_metrics(daemon_id, metrics)
    if report.resources, do: ExecutionPool.update_daemon_budget(daemon_id, report.resources)

    :ok =
      AccountChannel.broadcast_daemon_metrics(
        socket.assigns.user_id,
        Map.put(metrics, :id, daemon_id)
      )

    {:ok, metrics}
  end

  defp schedule_revalidation(socket) do
    case Application.get_env(:sacrum, @revalidate_interval, 30_000) do
      :infinity ->
        socket

      interval when is_integer(interval) and interval > 0 ->
        Process.send_after(self(), :revalidate_daemon_session, interval)
        socket

      _ ->
        socket
    end
  end
end
