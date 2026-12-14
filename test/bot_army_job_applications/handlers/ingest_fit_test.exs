defmodule BotArmyJobApplications.Handlers.IngestFitTest do
  use ExUnit.Case, async: false
  @moduletag :handlers

  import Mox

  alias BotArmyJobApplications.Handlers.IngestHandler
  alias BotArmyJobApplications.Scoring.Profile

  @fixture Path.expand("../../fixtures/resume_sample.md", __DIR__)

  setup :verify_on_exit!

  setup do
    {:ok, profile} = Profile.from_markdown(File.read!(@fixture), "fixture")
    Application.put_env(:bot_army_job_applications, :resume_profile, profile)

    on_exit(fn -> Application.delete_env(:bot_army_job_applications, :resume_profile) end)
    %{profile: profile}
  end

  defp message(role_title, jd_text) do
    %{
      "tenant_id" => "00000000-0000-0000-0000-000000000001",
      "user_id" => nil,
      "payload" => %{
        "company" => "Stripe",
        "role_title" => role_title,
        "jd_url" => "https://boards.greenhouse.io/stripe/jobs/99",
        "jd_text" => jd_text,
        "source" => "greenhouse"
      }
    }
  end

  test "a new listing is scored against the resume as it is stored" do
    tenant_id = "00000000-0000-0000-0000-000000000001"

    BotArmyJobApplications.ListingStoreMock
    # A qualifying listing makes the fit trigger read the store for a stored fit
    # translation. Nothing is stored here, so the read answers not_found.
    |> stub(:get, fn _tenant, _id -> {:error, :not_found} end)
    |> expect(:get_by_dedup_hash, fn ^tenant_id, _hash -> {:error, :not_found} end)
    |> expect(:create, fn attrs ->
      assert attrs["fit_score"] >= 7
      assert Enum.any?(attrs["fit_reasons"], &String.starts_with?(&1, "skills: "))
      {:ok, Map.put(attrs, "id", "new-id")}
    end)

    BotArmyJobApplications.ResumeStoreMock
    |> expect(:list, fn ^tenant_id -> {:error, :no_resumes} end)

    assert {:ok, {:created, listing}} =
             IngestHandler.handle_ingest(
               message(
                 "Senior Platform Engineer",
                 "Kubernetes, Terraform and AWS. Prometheus for observability."
               )
             )

    assert listing["fit_score"] >= 7
  end

  test "an unrelated listing is stored with a low score, not left unscored" do
    tenant_id = "00000000-0000-0000-0000-000000000001"

    BotArmyJobApplications.ListingStoreMock
    # A qualifying listing makes the fit trigger read the store for a stored fit
    # translation. Nothing is stored here, so the read answers not_found.
    |> stub(:get, fn _tenant, _id -> {:error, :not_found} end)
    |> expect(:get_by_dedup_hash, fn ^tenant_id, _hash -> {:error, :not_found} end)
    |> expect(:create, fn attrs ->
      assert is_integer(attrs["fit_score"])
      assert attrs["fit_score"] < 7
      {:ok, Map.put(attrs, "id", "new-id")}
    end)

    # A listing the local ranking already rejected does not get a resume read,
    # and therefore no LLM recommendation request: the free number answered.
    BotArmyJobApplications.ResumeStoreMock
    |> expect(:list, 0, fn _tenant -> {:error, :no_resumes} end)

    assert {:ok, {:created, _listing}} =
             IngestHandler.handle_ingest(
               message("Account Executive", "Quota carrying, mid-market accounts.")
             )
  end

  test "with no profile the listing is stored unscored rather than scored zero" do
    Application.delete_env(:bot_army_job_applications, :resume_profile)
    tenant_id = "00000000-0000-0000-0000-000000000001"

    BotArmyJobApplications.ListingStoreMock
    # A qualifying listing makes the fit trigger read the store for a stored fit
    # translation. Nothing is stored here, so the read answers not_found.
    |> stub(:get, fn _tenant, _id -> {:error, :not_found} end)
    |> expect(:get_by_dedup_hash, fn ^tenant_id, _hash -> {:error, :not_found} end)
    |> expect(:create, fn attrs ->
      refute Map.has_key?(attrs, "fit_score")
      refute Map.has_key?(attrs, "fit_reasons")
      {:ok, Map.put(attrs, "id", "new-id")}
    end)

    BotArmyJobApplications.ResumeStoreMock
    |> expect(:list, fn ^tenant_id -> {:error, :no_resumes} end)

    assert {:ok, {:created, _listing}} =
             IngestHandler.handle_ingest(message("Senior Platform Engineer", "Kubernetes."))
  end

  test "the location a fetcher read survives the ingest whitelist" do
    # 2,521 listings landed with `location: nil` while both fetchers set it:
    # `build_listing_attrs/4` is a whitelist and `location` was not on it.
    tenant_id = "00000000-0000-0000-0000-000000000001"

    BotArmyJobApplications.ListingStoreMock
    |> stub(:get, fn _tenant, _id -> {:error, :not_found} end)
    |> expect(:get_by_dedup_hash, fn ^tenant_id, _hash -> {:error, :not_found} end)
    |> expect(:create, fn attrs ->
      assert attrs["location"] == %{"name" => "Denver, CO", "kind" => "OnSite"}
      assert attrs["salary_range"] == %{"min" => 180_000, "max" => 240_000, "interval" => "year"}
      {:ok, Map.put(attrs, "id", "new-id")}
    end)

    # Incidental here: the subject is the whitelist, not the scoring gate.
    BotArmyJobApplications.ResumeStoreMock
    |> stub(:list, fn _tenant -> {:error, :no_resumes} end)

    message = %{
      "tenant_id" => tenant_id,
      "user_id" => nil,
      "payload" => %{
        "company" => "Acme",
        "role_title" => "Senior Platform Engineer",
        "jd_url" => "https://jobs.ashbyhq.com/acme/1",
        "jd_text" => "Kubernetes and Terraform.",
        "source" => "ashby",
        "location" => %{"name" => "Denver, CO", "kind" => "OnSite"},
        "salary_range" => %{"min" => 180_000, "max" => 240_000, "interval" => "year"}
      }
    }

    assert {:ok, {:created, _listing}} = IngestHandler.handle_ingest(message)
  end
end
