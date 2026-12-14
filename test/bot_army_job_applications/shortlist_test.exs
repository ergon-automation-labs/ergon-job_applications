defmodule BotArmyJobApplications.ShortlistTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Shortlist

  defp listing(attrs) do
    Map.merge(
      %{
        "id" => "11111111-1111-1111-1111-111111111111",
        "company" => "Acme",
        "role_title" => "Platform Engineer",
        "fit_score" => 8.0,
        "gtd_pushed" => false,
        "location" => %{"name" => "Remote", "remote" => true},
        "salary_range" => nil,
        "jd_url" => "https://example.test/job"
      },
      attrs
    )
  end

  describe "place/1" do
    test "a Colorado city is commutable" do
      assert Shortlist.place(%{"name" => "Denver, CO"}) == :colorado
      assert Shortlist.place(%{"name" => "Boulder, Colorado"}) == :colorado
    end

    test "remote is remote whether the flag or the name says so" do
      assert Shortlist.place(%{"name" => "Remote", "remote" => true}) == :remote
      assert Shortlist.place(%{"name" => "US - Remote"}) == :remote
      assert Shortlist.place(%{"name" => nil, "remote" => true}) == :remote
    end

    test "another city onsite is elsewhere" do
      assert Shortlist.place(%{"name" => "New York, NY", "remote" => false}) == :elsewhere
    end

    test "an uncaptured location is unknown, not elsewhere" do
      # Before 0.2.151 every listing was in this state. Treating it as
      # "elsewhere" would have emptied the shortlist while looking correct.
      assert Shortlist.place(nil) == :unknown
      assert Shortlist.place(%{}) == :unknown
    end
  end

  describe "rank/2" do
    test "fit decides first" do
      ranked =
        Shortlist.rank([
          listing(%{"role_title" => "Low", "fit_score" => 7.0}),
          listing(%{"role_title" => "High", "fit_score" => 9.5})
        ])

      assert Enum.map(ranked, & &1.listing["role_title"]) == ["High", "Low"]
    end

    test "at equal fit, Colorado beats remote beats elsewhere-onsite" do
      ranked =
        Shortlist.rank(
          [
            listing(%{"role_title" => "NYC", "location" => %{"name" => "New York"}}),
            listing(%{"role_title" => "Remote", "location" => %{"name" => "Remote"}}),
            listing(%{"role_title" => "Denver", "location" => %{"name" => "Denver, CO"}})
          ],
          include_anywhere: true
        )

      assert Enum.map(ranked, & &1.listing["role_title"]) == ["Denver", "Remote", "NYC"]
      assert Enum.map(ranked, & &1.where) == [:colorado, :remote, :elsewhere]
    end

    test "a role that states another city onsite is dropped" do
      ranked =
        Shortlist.rank([
          listing(%{"role_title" => "NYC", "location" => %{"name" => "New York"}}),
          listing(%{"role_title" => "Denver", "location" => %{"name" => "Denver, CO"}})
        ])

      assert Enum.map(ranked, & &1.listing["role_title"]) == ["Denver"]
    end

    test "a listing whose location nobody captured is kept and says so" do
      ranked = Shortlist.rank([listing(%{"location" => nil})])

      assert [%{where: :unknown}] = ranked
      assert Shortlist.item_text(hd(ranked).listing) =~ "location not captured"
    end

    test "a stated salary breaks a tie" do
      ranked =
        Shortlist.rank([
          listing(%{"role_title" => "Silent"}),
          listing(%{
            "role_title" => "Paid",
            "salary_range" => %{"min" => 220_000, "max" => 300_000, "interval" => "year"}
          })
        ])

      assert Enum.map(ranked, & &1.listing["role_title"]) == ["Paid", "Silent"]
    end

    test "an unscored listing is never shortlisted" do
      # "Not measured" is not a low score: a listing with no fit_score cannot be
      # claimed to clear a floor.
      ranked = Shortlist.rank([listing(%{"fit_score" => nil})])

      assert ranked == []
    end

    test "a listing already in the inbox is not queued twice" do
      assert Shortlist.rank([listing(%{"gtd_pushed" => true})]) == []
      assert length(Shortlist.rank([listing(%{"gtd_pushed" => true})], force: true)) == 1
    end

    test "the limit is honoured and capped" do
      listings = for n <- 1..40, do: listing(%{"role_title" => "Role #{n}"})

      assert length(Shortlist.rank(listings, limit: 3)) == 3
      assert length(Shortlist.rank(listings, limit: 500)) == 25
    end

    test "positions are numbered from one" do
      ranked = Shortlist.rank([listing(%{"role_title" => "A"}), listing(%{"role_title" => "B"})])

      assert Enum.map(ranked, & &1.position) == [1, 2]
    end
  end

  describe "item_text/1" do
    test "states fit, pay and place in one line" do
      text =
        Shortlist.item_text(
          listing(%{
            "company" => "Together AI",
            "role_title" => "AI Infrastructure Systems Engineer",
            "fit_score" => 10.0,
            "salary_range" => %{"min" => 220_000, "max" => 300_000, "interval" => "year"}
          })
        )

      assert text ==
               "Apply: Together AI — AI Infrastructure Systems Engineer (fit 10.0, $220K–$300K, remote)"
    end

    test "says no comp posted instead of showing zero" do
      text = Shortlist.item_text(listing(%{"salary_range" => nil}))

      assert text =~ "no comp posted"
      refute text =~ "$0"
    end

    test "an hourly range keeps the hour" do
      text =
        Shortlist.item_text(
          listing(%{"salary_range" => %{"min" => 65, "max" => 95, "interval" => "hour"}})
        )

      assert text =~ "$65–$95/hr"
    end
  end

  describe "task_event/3" do
    test "asks GTD to create one task with the fields already known" do
      # The door used to be `gtd.inbox.add` with one free-text line, and GTD
      # parsed it with an LLM. Two llm_proxy instances answer each
      # `llm.response.parse`, so one inbox item became two tasks on 2026-12-14.
      row =
        listing(%{
          "company" => "Anthropic",
          "role_title" => "IT Systems Engineer, macOS",
          "fit_score" => 9.0,
          "salary_range" => %{"min" => 285_000, "max" => 325_000, "interval" => "year"},
          "jd_url" => "https://boards.greenhouse.io/anthropic/jobs/1"
        })

      event = Shortlist.task_event(row, "tenant-1", "user-1")
      payload = event["payload"]

      assert event["event"] == "gtd.task.create"
      assert payload["title"] == "Apply: Anthropic — IT Systems Engineer, macOS"
      assert payload["description"] =~ "fit 9.0, $285K–$325K, remote"
      assert payload["description"] =~ "https://boards.greenhouse.io/anthropic/jobs/1"
      assert payload["status"] == "inbox"
      assert payload["project_id"] == "_inbox"
      assert payload["labels"] == ["job_shortlist"]
      assert payload["source"] == "job_shortlist"
      assert payload["source_metadata"]["listing_id"] == row["id"]
      refute Map.has_key?(payload, "raw_text")
    end

    test "an hourly range and a missing job page still make a whole task" do
      payload =
        Shortlist.task_event(
          listing(%{
            "salary_range" => %{"min" => 65, "max" => 95, "interval" => "hour"},
            "jd_url" => nil
          }),
          "tenant-1",
          "user-1"
        )["payload"]

      assert payload["description"] =~ "$65–$95/hr"
      refute payload["description"] =~ "https://"
      assert String.trim(payload["title"]) != ""
    end

    test "a foreign range keeps its currency on the task" do
      payload =
        Shortlist.task_event(
          listing(%{
            "salary_range" => %{"min" => 200_000, "max" => 300_000, "currency" => "CAD"}
          }),
          "tenant-1",
          "user-1"
        )["payload"]

      assert payload["description"] =~ "CAD 200K–CAD 300K"
    end
  end

  describe "the pay interval three fetchers spell three ways" do
    test "every spelling of a yearly range ranks and reads the same" do
      # Greenhouse's prose scan yields "year", Ashby's structured component
      # "1 year", Lever "per-year-salary". A rank that recognised one spelling
      # read the other two as "no pay stated" — the same number zero for a
      # different reason.
      for interval <- ["year", "1 year", "per-year-salary", "YEAR"] do
        salary = %{"min" => 200_000, "max" => 260_000, "interval" => interval}

        row =
          listing(%{
            "salary_range" => salary,
            "location" => %{"name" => "Remote", "remote" => true}
          })

        assert Shortlist.interval_of(salary) == "year"
        assert [entry] = Shortlist.rank([row], min_fit: 0.0)
        assert entry.rank == row["fit_score"] + 1.5 + 1.0
        assert Shortlist.item_text(row) =~ "$200K\u2013$260K"
      end
    end

    test "an unknown interval says so instead of implying a year" do
      salary = %{"min" => 200_000, "max" => 260_000, "interval" => "per-month"}

      assert Shortlist.interval_of(salary) == nil
      refute Shortlist.item_text(listing(%{"salary_range" => salary})) =~ "no comp posted"
      assert Shortlist.item_text(listing(%{"salary_range" => salary})) =~ "period not stated"
    end

    test "a non-USD range keeps its currency in the line a human reads" do
      salary = %{"min" => 254_600, "max" => 317_580, "currency" => "CAD", "interval" => "year"}

      assert Shortlist.item_text(listing(%{"salary_range" => salary})) =~ "CAD 255K–CAD 318K"
    end
  end

  describe "remote that is not reachable from Denver" do
    test "a remote role stated only from another country is not remote here" do
      # 233 of the 868 "remote" listings on 2026-12-14 said remote from Canada,
      # Brazil, Singapore, EMEA or APAC only. Ranking them as remote put a
      # Toronto support role above a United States one.
      for name <- [
            "Remote (Canada)",
            "Toronto",
            "Remote - Brazil",
            "Remote, EMEA",
            "Remote, APAC"
          ] do
        assert Shortlist.place(%{"name" => name, "remote" => true}) == :elsewhere
      end
    end

    test "a place that also names the United States is still remote" do
      assert Shortlist.place(%{"name" => "Remote - US and Canada", "remote" => true}) == :remote
      assert Shortlist.place(%{"name" => "Remote, United States", "remote" => true}) == :remote
      assert Shortlist.place(%{"name" => "Toronto / Remote (US)", "remote" => true}) == :remote
    end

    test "a word boundary keeps Indiana a state" do
      assert Shortlist.place(%{"name" => "Indianapolis, Indiana"}) == :elsewhere
      assert Shortlist.place(%{"name" => "Remote - India"}) == :elsewhere
    end

    test "Colorado still wins over a foreign secondary" do
      assert Shortlist.place(%{
               "name" => "Denver, CO",
               "secondary" => ["Toronto, Canada"]
             }) == :colorado
    end
  end

  describe "a salary that is not in dollars" do
    test "earns no pay bonus and prints its own currency" do
      # One Cohere posting in Seoul states 230,000,000 KRW. It read as a $230M
      # salary: the largest pay bonus in the radar, for the least comparable
      # number in it.
      salary = %{
        "min" => 230_000_000,
        "max" => 260_000_000,
        "currency" => "KRW",
        "interval" => "year"
      }

      row = listing(%{"fit_score" => 8.0, "salary_range" => salary})
      assert [entry] = Shortlist.rank([row], min_fit: 0.0)
      assert entry.rank == 8.0 + 1.5
      assert Shortlist.item_text(row) =~ "KRW"
      refute Shortlist.item_text(row) =~ "$"
    end
  end
end
