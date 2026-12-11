defmodule Sacrum.Realtime.Cdc.Config do
  @moduledoc false

  alias Sacrum.Realtime.Cdc.ReplicationGate

  @default_tables ~w(
    tasks
    workflows
    workflow_steps
    step_transitions
    workflow_transitions
    step_executions
    task_runs
    task_sections
    task_dependencies
    code_refs
    artifacts
    artifact_links
    daemons
    chat_catalog_entries
    review_threads
    notifications
  )

  @default_max_transaction_changes 5_000
  @default_max_transaction_bytes 32 * 1024 * 1024
  @default_lag_warning_bytes 256 * 1024 * 1024
  @default_reset_threshold_bytes 1024 * 1024 * 1024
  @default_reset_retry_attempts 15
  @default_reset_retry_interval_ms 5_000

  @spec start_consumer?() :: boolean()
  def start_consumer?, do: Keyword.get(cdc_config(), :start_consumer, false)

  @spec slot_name() :: String.t()
  def slot_name, do: Keyword.fetch!(cdc_config(), :slot_name)

  @spec lag_warning_bytes() :: pos_integer()
  def lag_warning_bytes,
    do: Keyword.get(cdc_config(), :lag_warning_bytes, @default_lag_warning_bytes)

  @spec slot_reset() :: keyword()
  def slot_reset do
    cdc_config = cdc_config()

    [
      threshold_bytes:
        Keyword.get(cdc_config, :reset_threshold_bytes, @default_reset_threshold_bytes),
      retry_attempts:
        Keyword.get(cdc_config, :reset_retry_attempts, @default_reset_retry_attempts),
      retry_interval_ms:
        Keyword.get(cdc_config, :reset_retry_interval_ms, @default_reset_retry_interval_ms)
    ]
  end

  @spec transaction_budget() :: keyword()
  def transaction_budget do
    cdc_config = cdc_config()

    [
      max_changes:
        Keyword.get(cdc_config, :max_transaction_changes, @default_max_transaction_changes),
      max_bytes: Keyword.get(cdc_config, :max_transaction_bytes, @default_max_transaction_bytes)
    ]
  end

  @spec walex_config() :: keyword()
  def walex_config do
    cdc_config = cdc_config()
    repo_config = Application.get_env(:sacrum, Sacrum.Repo, [])

    Keyword.merge(
      [
        name: Sacrum,
        publication: Keyword.fetch!(cdc_config, :publication),
        subscriptions: Keyword.get(cdc_config, :subscriptions, @default_tables),
        modules: Keyword.get(cdc_config, :modules, [Sacrum.Realtime.Cdc.WalExConsumer]),
        slot_name: Keyword.fetch!(cdc_config, :slot_name),
        durable_slot: Keyword.get(cdc_config, :durable_slot, true),
        message_middleware: ReplicationGate.middleware(transaction_budget())
      ],
      database_config(repo_config)
    )
  end

  defp cdc_config, do: Application.get_env(:sacrum, :cdc, [])

  defp database_config(repo_config) do
    case Keyword.get(repo_config, :url) do
      nil ->
        [
          hostname: Keyword.get(repo_config, :hostname, "localhost"),
          username: Keyword.fetch!(repo_config, :username),
          password: Keyword.get(repo_config, :password, ""),
          port: Keyword.get(repo_config, :port, 5432),
          database: Keyword.fetch!(repo_config, :database)
        ]

      url ->
        [url: url]
    end
  end
end
