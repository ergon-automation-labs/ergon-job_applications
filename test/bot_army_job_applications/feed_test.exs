defmodule BotArmyJobApplications.FeedTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Feed

  defp listing(attrs), do: Map.merge(%{"company" => "Co", "role_title" => "Engineer"}, attrs)

  describe "score_of/1" do
    test "prefers the radar's own ranking, then the older numbers" do
      assert Feed.score_of(listing(%{"fit_score" => 9, "sieve_score" => 3})) == 9
      assert Feed.score_of(listing(%{"recommendation_score" => 5})) == 5
      assert Feed.score_of(listing(%{"sieve_score" => 0})) == 0
      assert Feed.score_of(listing(%{})) == nil
    end
  end

  describe "filter/2" do
    test "keeps what clears the floor and drops what was never measured" do
      listings = [
        listing(%{"fit_score" => 8}),
        listing(%{"fit_score" => 3}),
        listing(%{})
      ]

      assert [%{"fit_score" => 8}] = Feed.filter(listings, 7)
    end

    test "no floor keeps everything, including unscored listings" do
      listings = [listing(%{"fit_score" => 3}), listing(%{})]
      assert Feed.filter(listings, nil) == listings
    end
  end

  describe "order/2" do
    test "score puts the best first and the unscored last" do
      listings = [
        listing(%{"company" => "unscored"}),
        listing(%{"company" => "good", "fit_score" => 9}),
        listing(%{"company" => "weak", "fit_score" => 2})
      ]

      assert ["good", "weak", "unscored"] =
               listings |> Feed.order("score") |> Enum.map(& &1["company"])
    end

    test "date is newest first and company is alphabetical" do
      listings = [
        listing(%{"company" => "b", "inserted_at" => "2026-12-01"}),
        listing(%{"company" => "a", "inserted_at" => "2026-12-11"})
      ]

      assert ["a", "b"] = listings |> Feed.order("date") |> Enum.map(& &1["company"])
      assert ["a", "b"] = listings |> Feed.order("company") |> Enum.map(& &1["company"])
    end
  end

  describe "page/2" do
    test "a page is filtered, ordered, capped, and honest about its size" do
      listings = for n <- 1..10, do: listing(%{"fit_score" => n, "company" => "c#{n}"})

      page = Feed.page(listings, sort_by: "score", min_score: 5, limit: 3)

      assert length(page) == 3
      assert Enum.map(page, & &1["fit_score"]) == [10, 9, 8]
      assert Feed.max_limit() == 100
    end
  end
end
