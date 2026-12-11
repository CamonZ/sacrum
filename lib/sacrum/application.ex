defmodule Sacrum.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      SacrumWeb.Telemetry,
      Sacrum.Repo,
      {DNSCluster, query: Application.get_env(:sacrum, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Sacrum.PubSub},
      # Daemon presence tracking
      Sacrum.DaemonRegistry,
      {Registry, keys: :unique, name: Sacrum.DaemonConnectionRegistry},
      # Per-execution harness session-log ingestion; starts before and stops
      # after the Endpoint that serves its requests
      {Registry, keys: :unique, name: Sacrum.Accounts.SessionLogs.IngestionRegistry},
      # Writer tasks outlive the ingestion processes that await them on shutdown
      {Task.Supervisor, name: Sacrum.Accounts.SessionLogs.IngestionWriterSupervisor},
      {DynamicSupervisor, name: Sacrum.Accounts.SessionLogs.IngestionSupervisor},
      Sacrum.Realtime.Cdc.SlotReset,
      # Start to serve requests before Absinthe.Subscription
      SacrumWeb.Endpoint,
      # Absinthe subscriptions (must come after Endpoint)
      {Absinthe.Subscription, SacrumWeb.Endpoint},
      # WalEx CDC projection for default-client realtime events
      Sacrum.Realtime.Cdc.Supervisor,
      # Task registry for orchestration
      {Registry, keys: :unique, name: Sacrum.Orchestrator.TaskRegistry},
      # Orchestrator supervision tree
      Sacrum.Orchestrator.Supervisor
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Sacrum.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    SacrumWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
