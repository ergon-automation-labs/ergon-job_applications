defmodule BotArmyJobApplications.Repo.Migrations.AddFitScoreToListings do
  use Ecto.Migration

  @moduledoc """
  The radar's own ranking, from the resume.

  `sieve_score` answers "does this listing describe the problem we solve" and is
  produced by another bot for a different corpus; it is NULL for every
  board-sourced listing. `fit_score` answers "is this job hers", is computed
  here from the PARA resumes, and is NULL only when no resume is readable —
  which is a different statement and must stay visible as one.
  """

  def change do
    alter table(:listings) do
      add_if_not_exists(:fit_score, :integer)
      add_if_not_exists(:fit_reasons, {:array, :string}, default: [])
    end
  end
end
