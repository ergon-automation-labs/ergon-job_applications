defmodule BotArmyJobApplications.Ingestion.LeverFetcherTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Ingestion.LeverFetcher

  # Shaped like a real Palantir posting from
  # https://api.lever.co/v0/postings/palantir?mode=json
  @posting %{
    "text" => "Forward Deployed Infrastructure Engineer",
    "hostedUrl" => "https://jobs.lever.co/palantir/abc123",
    "descriptionPlain" => "Deploy our platform on customer infrastructure.",
    "categories" => %{"location" => "Denver, CO", "team" => "Deployment"},
    "salaryRange" => %{
      "min" => 130_000,
      "max" => 190_000,
      "currency" => "USD",
      "interval" => "per-year-salary"
    }
  }

  describe "to_listing_payload/3" do
    test "carries the place Lever states, in the same shape Ashby uses" do
      payload = LeverFetcher.to_listing_payload(@posting, "palantir", "Palantir")

      assert payload["source"] == "lever"
      assert payload["company"] == "Palantir"
      assert payload["role_title"] == "Forward Deployed Infrastructure Engineer"
      assert payload["jd_url"] == "https://jobs.lever.co/palantir/abc123"

      assert payload["location"] == %{
               "name" => "Denver, CO",
               "kind" => "OnSite",
               "remote" => false,
               "secondary" => []
             }

      assert payload["salary_range"]["min"] == 130_000
      assert payload["salary_range"]["max"] == 190_000
    end

    test "a posting Lever has marked remote is remote for the shortlist too" do
      posting = put_in(@posting, ["categories", "location"], "Remote - US")

      payload = LeverFetcher.to_listing_payload(posting, "palantir", "Palantir")

      assert payload["location"]["remote"] == true
      assert payload["location"]["kind"] == "Remote"
    end

    test "a posting with no categories is stored without a place, not with a blank one" do
      posting = Map.delete(@posting, "categories")

      assert LeverFetcher.to_listing_payload(posting, "palantir", "Palantir")["location"] == nil
    end
  end

  describe "location/1" do
    test "is total on the shapes a board answers with" do
      assert LeverFetcher.location(nil) == nil
      assert LeverFetcher.location("") == nil
      assert LeverFetcher.location(%{}) == nil
    end
  end
end
