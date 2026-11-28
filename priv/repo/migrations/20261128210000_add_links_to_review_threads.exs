defmodule Sacrum.Repo.Migrations.AddLinksToReviewThreads do
  use Ecto.Migration

  def change do
    alter table(:review_threads) do
      add :links, :jsonb, null: false, default: "[]"
    end

    create constraint(:review_threads, :review_threads_links_array,
             check: "jsonb_typeof(links) = 'array'"
           )
  end
end
