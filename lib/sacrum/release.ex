defmodule Sacrum.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """

  alias Sacrum.Repo.TaskRuns

  @app :sacrum

  # Rolling back this version drops the policy that active distributed trees recover by.
  @distributed_placement 20_261_230_190_053

  @spec migrate() :: [:ok | {:error, term()}]
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  @doc """
  Rolls back every migration down to and including `version`.

  Raises before changing the schema when that would strand distributed runs.
  Stop all workers first, because the check cannot see later admissions.
  """
  @spec rollback(module(), integer()) :: {:ok, term(), term()}
  def rollback(repo, version) do
    load_app()

    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, fn repo ->
        ensure_placement_recoverable!(repo, version)
        Ecto.Migrator.run(repo, :down, to: version)
      end)
  end

  defp ensure_placement_recoverable!(repo, version) do
    drops_policy? =
      version <= @distributed_placement and
        @distributed_placement in Ecto.Migrator.migrated_versions(repo)

    with true <- drops_policy?,
         {:error, reason} <- TaskRuns.check_placement_downgrade() do
      raise "rollback to #{version} refused: #{reason}"
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
