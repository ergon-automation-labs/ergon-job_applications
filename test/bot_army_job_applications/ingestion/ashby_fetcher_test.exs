defmodule BotArmyJobApplications.Ingestion.AshbyFetcherTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Ingestion.AshbyFetcher

  # Shaped like a real Modal posting from
  # https://api.ashbyhq.com/posting-api/job-board/modal?includeCompensation=true
  @posting %{
    "id" => "9b33ebe7-e829-4f03-97ba-5c94dbd7daf6",
    "title" => "Member of Technical Staff - Systems",
    "location" => "New York",
    "secondaryLocations" => [%{"location" => "San Francisco"}],
    "isRemote" => false,
    "isListed" => true,
    "workplaceType" => "OnSite",
    "jobUrl" => "https://jobs.ashbyhq.com/modal/9b33ebe7",
    "applyUrl" => "https://jobs.ashbyhq.com/modal/9b33ebe7/application",
    "descriptionPlain" => "Build the container runtime.",
    "compensation" => %{
      "compensationTierSummary" => "$220K – $300K • Offers Equity",
      "compensationTiers" => [
        %{
          "components" => [
            %{
              "compensationType" => "Salary",
              "interval" => "YEAR",
              "currencyCode" => "USD",
              "minValue" => 220_000,
              "maxValue" => 300_000
            }
          ]
        }
      ]
    }
  }

  test "an Ashby posting becomes an ingest payload" do
    payload = AshbyFetcher.to_listing_payload(@posting, "modal", "Modal")

    assert payload["source"] == "ashby"
    assert payload["company"] == "Modal"
    assert payload["role_title"] == "Member of Technical Staff - Systems"
    assert payload["jd_url"] == "https://jobs.ashbyhq.com/modal/9b33ebe7"
    assert payload["jd_text"] == "Build the container runtime."
    assert payload["source_url"] == "https://jobs.ashbyhq.com/modal"
    assert payload["discovered_at"] =~ "T"
  end

  test "the location keeps the two facts Greenhouse does not give" do
    # With no location the radar could not tell a Denver-commutable role from a
    # New York one; with no remote flag it could not tell remote from onsite.
    location = AshbyFetcher.to_listing_payload(@posting, "modal", "Modal")["location"]

    assert location["name"] == "New York"
    assert location["kind"] == "OnSite"
    assert location["remote"] == false
    assert location["secondary"] == ["San Francisco"]
  end

  test "a remote posting says so" do
    remote = %{@posting | "isRemote" => true, "workplaceType" => "Remote", "location" => "Remote"}

    location = AshbyFetcher.to_listing_payload(remote, "modal", "Modal")["location"]

    assert location["remote"] == true
    assert location["kind"] == "Remote"
  end

  test "pay is read from the structured compensation object" do
    salary = AshbyFetcher.to_listing_payload(@posting, "modal", "Modal")["salary_range"]

    assert salary == %{
             "min" => 220_000,
             "max" => 300_000,
             "currency" => "USD",
             "interval" => "year"
           }
  end

  test "a posting that states no pay is unmeasured" do
    payload =
      AshbyFetcher.to_listing_payload(%{@posting | "compensation" => nil}, "modal", "Modal")

    assert payload["salary_range"] == nil
  end

  test "a posting with no location at all is nil rather than an empty map" do
    bare = %{@posting | "location" => nil, "secondaryLocations" => []}

    assert AshbyFetcher.to_listing_payload(bare, "modal", "Modal")["location"] == nil
  end
end
