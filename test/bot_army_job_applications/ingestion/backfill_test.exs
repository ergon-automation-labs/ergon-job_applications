defmodule BotArmyJobApplications.Ingestion.BackfillTest do
  use ExUnit.Case, async: false

  import Mox

  alias BotArmyJobApplications.Ingestion.Backfill

  setup :verify_on_exit!

  setup do
    previous = Application.get_env(:bot_army_job_applications, :ingestion_boards)

    on_exit(fn ->
      if previous do
        Application.put_env(:bot_army_job_applications, :ingestion_boards, previous)
      else
        Application.delete_env(:bot_army_job_applications, :ingestion_boards)
      end
    end)

    :ok
  end

  @tenant "00000000-0000-0000-0000-000000000001"

  @payload %{
    "company" => "CoreWeave",
    "role_title" => "Senior Systems Engineer",
    "jd_url" => "https://coreweave.com/careers/job?1",
    "location" => %{"name" => "Denver, CO", "kind" => "OnSite", "remote" => false},
    "salary_range" => %{"min" => 180_000, "max" => 240_000, "interval" => "1 year"}
  }

  describe "attrs_to_fill/2" do
    test "fills a field that is empty here and present in the fetch" do
      # The listing was ingested on 2026-12-11, before `location` was carried at
      # all: re-ingesting it answers `:duplicate` and writes nothing.
      attrs = Backfill.attrs_to_fill(%{"location" => nil, "salary_range" => nil}, @payload)

      assert attrs["location"]["name"] == "Denver, CO"
      assert attrs["salary_range"]["min"] == 180_000
    end

    test "leaves a field that already holds an answer" do
      measured = %{"name" => "Remote (US)", "kind" => "Remote", "remote" => true}

      attrs =
        Backfill.attrs_to_fill(%{"location" => measured, "salary_range" => nil}, @payload)

      refute Map.has_key?(attrs, "location")
      assert attrs["salary_range"]["max"] == 240_000
    end

    test "a fetch that produced nothing is not evidence the field is empty-free" do
      payload = Map.merge(@payload, %{"location" => nil, "salary_range" => nil})

      assert Backfill.attrs_to_fill(%{"location" => nil}, payload) == %{}
    end

    test "total on inputs that are not maps" do
      assert Backfill.attrs_to_fill(nil, @payload) == %{}
      assert Backfill.attrs_to_fill(%{}, nil) == %{}
    end
  end

  describe "backfill/1" do
    test "matches the stored row by the same dedup hash the ingest path uses" do
      Application.put_env(:bot_army_job_applications, :ingestion_boards, [
        %{"source" => "greenhouse", "board_token" => "coreweave", "company_name" => "CoreWeave"}
      ])

      expect(BotArmyJobApplications.ListingStoreMock, :get_by_dedup_hash, fn tenant, hash ->
        assert tenant == @tenant
        # Same hash the ingest path computes, so a board re-read lands on the row
        # that already exists instead of creating a second copy of it.
        assert hash ==
                 BotArmyJobApplications.Ingestion.Dedup.dedup_hash(
                   "CoreWeave",
                   "Senior Systems Engineer",
                   "https://coreweave.com/careers/job?1"
                 )

        {:ok, %{"id" => "listing-1", "location" => nil, "salary_range" => nil}}
      end)

      expect(BotArmyJobApplications.ListingStoreMock, :update, fn tenant, id, attrs ->
        assert {tenant, id} == {@tenant, "listing-1"}
        assert attrs["location"]["name"] == "Denver, CO"
        {:ok, %{"id" => id}}
      end)

      assert {:ok, totals} =
               Backfill.backfill(fetcher: fn _board -> {:ok, [@payload]} end)

      assert totals == %{boards: 1, seen: 1, filled: 1, skipped: 0}
    end

    test "a dry run counts the same work and writes nothing" do
      Application.put_env(:bot_army_job_applications, :ingestion_boards, [
        %{"source" => "greenhouse", "board_token" => "coreweave", "company_name" => "CoreWeave"}
      ])

      expect(BotArmyJobApplications.ListingStoreMock, :get_by_dedup_hash, fn _tenant, _hash ->
        {:ok, %{"id" => "listing-1", "location" => nil, "salary_range" => nil}}
      end)

      assert {:ok, totals} =
               Backfill.backfill(fetcher: fn _board -> {:ok, [@payload]} end, dry_run: true)

      assert totals.filled == 1
    end

    test "a board that fails to answer is skipped, not fatal to the run" do
      Application.put_env(:bot_army_job_applications, :ingestion_boards, [
        %{"source" => "ashby", "board_token" => "modal", "company_name" => "Modal"},
        %{"source" => "greenhouse", "board_token" => "coreweave", "company_name" => "CoreWeave"}
      ])

      expect(BotArmyJobApplications.ListingStoreMock, :get_by_dedup_hash, fn _t, _h ->
        {:error, :not_found}
      end)

      fetcher = fn
        %{source: "ashby"} -> {:error, :timeout}
        %{source: "greenhouse"} -> {:ok, [@payload]}
      end

      assert {:ok, totals} = Backfill.backfill(fetcher: fetcher)
      assert totals == %{boards: 1, seen: 1, filled: 0, skipped: 1}
    end

    test "a source filter keeps a board out of the run" do
      Application.put_env(:bot_army_job_applications, :ingestion_boards, [
        %{"source" => "ashby", "board_token" => "modal", "company_name" => "Modal"}
      ])

      fetcher = fn board -> flunk("should not fetch #{inspect(board)}") end

      assert {:ok, %{boards: 0, seen: 0}} =
               Backfill.backfill(fetcher: fetcher, sources: ["greenhouse"])
    end
  end
end
