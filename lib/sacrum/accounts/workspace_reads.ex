defmodule Sacrum.Accounts.WorkspaceReads do
  @moduledoc "Resolves read authority from current ownership, never from a requested path."
  alias Sacrum.DaemonConnectionRegistry
  alias Sacrum.Repo

  @spec resolve(map(), map()) :: {:ok, map()} | :unavailable
  def resolve(
        %{current_user: %{id: user}, api_token_id: token},
        %{
          "version" => 1,
          "project_id" => project,
          "task_id" => task,
          "location_id" => location,
          "operation" => op
        } = params
      )
      when map_size(params) == 5 and op in ["changes", "conversation"] do
    with true <- enabled?(),
         {:ok, project} <- Ecto.UUID.cast(project),
         {:ok, task} <- Ecto.UUID.cast(task),
         {:ok, location} <- Ecto.UUID.cast(location),
         {daemon, generation, workspace} when not is_nil(workspace) <-
           Repo.ProjectLocations.read_owner(user, token, project, task, location),
         [{pid, %{user_id: ^user, credential_id: credential}}] <-
           DaemonConnectionRegistry.lookup(daemon) do
      scope = %{
        version: 1,
        request_id: Ecto.UUID.generate(),
        operation: op,
        user_id: user,
        project_id: project,
        task_id: task,
        location_id: location,
        daemon_id: daemon,
        generation: generation
      }

      {:ok,
       %{
         scope: scope,
         token: token,
         workspace: workspace,
         pid: pid,
         credential: credential,
         deadline:
           System.monotonic_time(:millisecond) +
             Application.get_env(:sacrum, :workspace_read_timeout_ms, 10_000)
       }}
    else
      _ -> :unavailable
    end
  end

  def resolve(_, _), do: :unavailable

  @spec status(map()) :: :ok | :timeout | :unavailable
  def status(%{
        scope: s,
        token: token,
        workspace: workspace,
        credential: credential,
        pid: pid,
        deadline: deadline
      }) do
    expected = {s.daemon_id, s.generation, workspace}

    with true <- enabled?(),
         [{^pid, %{credential_id: ^credential}}] <- DaemonConnectionRegistry.lookup(s.daemon_id),
         {:ok, _, _} <- Repo.Daemons.revalidate_access(s.daemon_id, credential),
         ^expected <-
           Repo.ProjectLocations.read_owner(
             s.user_id,
             token,
             s.project_id,
             s.task_id,
             s.location_id
           ) do
      if System.monotonic_time(:millisecond) < deadline, do: :ok, else: :timeout
    else
      _ -> :unavailable
    end
  end

  defp enabled?, do: Application.get_env(:sacrum, :workspace_reads, false) == true
end
