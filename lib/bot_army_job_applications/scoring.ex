defmodule BotArmyJobApplications.Scoring do
  @moduledoc """
  The radar's ranking: how well a listing matches the resumes in PARA.

  One entry point, because the callers (ingest, the rescore door, tests) must
  not each decide what happens when there is no profile. The rule is the same
  everywhere: no profile means no number.

  Tests set `:resume_profile` to a profile struct so scoring can be asserted
  without a vault or a broker; production reads the cached profile.
  """

  alias BotArmyJobApplications.Scoring.{Fit, Profile, ResumeProfile}

  @doc "The profile to score with, and how it was obtained."
  @spec profile() :: {:ok, Profile.t()} | {:error, term()}
  def profile do
    case Application.get_env(:bot_army_job_applications, :resume_profile) do
      %Profile{} = profile -> {:ok, profile}
      _ -> ResumeProfile.profile()
    end
  end

  @doc "Score a listing (attrs map or stored map) against the current profile."
  @spec score(map()) ::
          {:ok, %{score: non_neg_integer(), reasons: [String.t()]}} | {:error, term()}
  def score(listing) when is_map(listing) do
    with {:ok, profile} <- profile(), do: Fit.score(listing, profile)
  end

  @doc "The score at which a listing is worth looking at."
  def threshold, do: Fit.threshold()
end
