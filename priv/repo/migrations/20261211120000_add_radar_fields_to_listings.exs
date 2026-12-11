defmodule BotArmyJobApplications.Repo.Migrations.AddRadarFieldsToListings do
  use Ecto.Migration

  # The radar is a view over three facts about a listing: how strongly its text
  # matched the problem-marker library, the translation that was produced from
  # it, and when that translation was produced. None of them had a column, so
  # `sieve_score` was dropped at ingest and `paradigm_translation` was dropped
  # by the store's own re-read — the translator ran and its answer had no home.
  #
  # NULL means "not sieved" / "not translated yet". Absence is a state, not a 0,
  # so the UI can say "unsynthesized" instead of inventing a score.
  def change do
    alter table(:listings) do
      add(:sieve_score, :integer)
      add(:paradigm_translation, :map)
      add(:synthesized_at, :naive_datetime)
    end

    create(index(:listings, [:sieve_score]))
  end
end
