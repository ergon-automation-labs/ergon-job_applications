defmodule BotArmyJobApplications.Feed do
  @moduledoc """
  One page of the radar feed: filtered and ordered by a number that exists.

  A listing can carry three different numbers, and for a board-sourced listing
  only the last one is ever set:

    * `recommendation_score` — an LLM judgement on an application flow
    * `sieve_score` — `bot_army_rss_polling`'s pain-marker sieve (RSS corpus)
    * `fit_score` — this bot's own ranking against the resumes in PARA

  Ordering by `recommendation_score` alone sorted 2498 listings whose value was
  `nil`, which is to say it did not sort them at all. `score_of/1` falls through
  the three so a feed with a `score` sort is ordered by whatever is known, and
  `min_score` filters on the same number — a listing with no number at all can
  never be claimed to clear a floor, so it is left out rather than counted as
  zero.
  """

  @default_limit 100

  @doc "The number a listing is ordered and filtered by, or `nil` if unscored."
  @spec score_of(map()) :: number() | nil
  def score_of(listing) when is_map(listing) do
    [listing["fit_score"], listing["recommendation_score"], listing["sieve_score"]]
    |> Enum.find(&is_number/1)
  end

  def score_of(_), do: nil

  @doc """
  Keep listings at or above `min_score`. `nil`/absent min_score keeps everything.

  Unscored listings are excluded when a floor is given: "at least 7" cannot be
  true of a listing nobody measured.
  """
  def filter(listings, min_score) when is_list(listings) and is_number(min_score) do
    Enum.filter(listings, fn listing ->
      case score_of(listing) do
        nil -> false
        score -> score >= min_score
      end
    end)
  end

  def filter(listings, _min_score) when is_list(listings), do: listings

  @doc """
  Order listings by `sort_by`:

    * `"date"` (default) — newest first
    * `"company"` — alphabetical
    * `"score"` — best first; unscored listings last, never first by accident
  """
  def order(listings, sort_by) when is_list(listings) do
    case sort_by do
      "company" ->
        Enum.sort_by(listings, &(&1["company"] || ""), :asc)

      "score" ->
        Enum.sort_by(listings, fn listing ->
          case score_of(listing) do
            nil -> {1, 0}
            score -> {0, -score}
          end
        end)

      _ ->
        Enum.sort_by(listings, &(&1["inserted_at"] || ""), :desc)
    end
  end

  @doc """
  Filter, order, and take a page. `limit` is capped at #{@default_limit} on the
  wire because a feed page is a page, not a dump.
  """
  def page(listings, opts) when is_list(listings) do
    limit = Keyword.get(opts, :limit, @default_limit)

    listings
    |> filter(Keyword.get(opts, :min_score))
    |> order(Keyword.get(opts, :sort_by, "date"))
    |> Enum.take(limit)
  end

  @doc "The largest page a caller may ask for."
  def max_limit, do: @default_limit
end
