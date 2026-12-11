defmodule Sacrum.Repo.Migrations.RemoveSessionLogsFromCdcPublication do
  use Ecto.Migration

  @publication "sacrum_cdc_publication"

  def up do
    execute("""
    DO $$
    BEGIN
      IF EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = '#{@publication}' AND tablename = 'session_logs'
      ) THEN
        ALTER PUBLICATION #{@publication} DROP TABLE session_logs;
      END IF;
    END
    $$;
    """)

    execute("ALTER TABLE session_logs REPLICA IDENTITY DEFAULT")
  end

  def down do
    execute("ALTER TABLE session_logs REPLICA IDENTITY FULL")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = '#{@publication}')
         AND NOT EXISTS (
           SELECT 1
           FROM pg_publication_tables
           WHERE pubname = '#{@publication}' AND tablename = 'session_logs'
         ) THEN
        ALTER PUBLICATION #{@publication} ADD TABLE session_logs;
      END IF;
    END
    $$;
    """)
  end
end
