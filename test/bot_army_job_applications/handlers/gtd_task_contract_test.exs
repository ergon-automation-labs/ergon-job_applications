defmodule BotArmyJobApplications.Handlers.GtdTaskContractTest do
  @moduledoc """
  The three doors that used to send `gtd.inbox.add` a payload without
  `raw_text` — the one field GTD validates first — and were therefore answered
  `{:missing_field, "raw_text"}` and dropped. Air's gtd log held 25 such
  rejections on 2026-12-14 and no task from any of them.

  These assert the envelope each producer now sends: a `gtd.task.create` whose
  title is decided here, not by a parser, and whose payload names the thing it
  is about.
  """

  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Handlers.{
    ApplicationHandler,
    DigestHandler,
    InterviewPrepHandler
  }

  alias BotArmyJobApplications.NATS.Publisher

  @application %{
    "id" => "38f2a1c4-1e5d-4a4f-9d2b-0b5f1f5a1c11",
    "listing_id" => "b0e1c3d2-8a91-4a01-9f7e-2c4b5d6e7f80",
    "company" => "Acme",
    "role_title" => "Platform Engineer",
    "jd_url" => "https://example.com/jobs/42",
    "tenant_id" => "00000000-0000-0000-0000-000000000001",
    "user_id" => "00000000-0000-0000-0000-000000000002"
  }

  describe "gtd_milestone_event/2 — an application milestone" do
    test "is a task create with the milestone as its title" do
      event = ApplicationHandler.gtd_milestone_event(@application, "phone_screen")
      assert event["event"] == "gtd.task.create"
      assert event["payload"]["title"] == "Phone screen: Acme - Platform Engineer"
      assert Publisher.derive_subject(event["event"]) == "gtd.task.create"
    end

    test "names the state, the company and the job page in the description" do
      description =
        ApplicationHandler.gtd_milestone_event(@application, "offer")["payload"]["description"]

      assert description =~ "offer"
      assert description =~ "Acme"
      assert description =~ "https://example.com/jobs/42"
    end

    test "lands in the inbox under the follow-up label, keeping the context" do
      payload = ApplicationHandler.gtd_milestone_event(@application, "technical")["payload"]
      assert payload["status"] == "inbox"
      assert payload["project_id"] == "_inbox"
      assert payload["labels"] == ["job_followup"]
      assert payload["context"] == "recruiting"
      assert payload["source_metadata"]["application_id"] == @application["id"]
      assert payload["source_metadata"]["state"] == "technical"
    end

    test "an unknown state still yields a follow-up rather than a crash" do
      event = ApplicationHandler.gtd_milestone_event(@application, "ghosted")
      assert event["payload"]["title"] == "Follow up: Acme - Platform Engineer"
      assert event["payload"]["context"] == "inbox"
    end

    test "carries no raw_text, because nothing here needs parsing" do
      refute Map.has_key?(
               ApplicationHandler.gtd_milestone_event(@application, "offer")["payload"],
               "raw_text"
             )
    end
  end

  describe "gtd_prep_task_event/3 — interview prep is ready" do
    test "is a task create named after the company and the role" do
      event = InterviewPrepHandler.gtd_prep_task_event(@application, "t1", "u1")
      assert event["event"] == "gtd.task.create"
      assert event["payload"]["title"] == "Interview prep ready: Acme — Platform Engineer"
    end

    test "keeps the application and the type for traceability" do
      payload = InterviewPrepHandler.gtd_prep_task_event(@application, "t1", "u1")["payload"]
      assert payload["labels"] == ["job_interview_prep"]
      assert payload["source_metadata"]["application_id"] == @application["id"]
      assert payload["source_metadata"]["type"] == "interview_prep"
      assert payload["description"] =~ "before the call"
    end
  end

  describe "gtd_digest_event/3 — a digest that names work" do
    @digest %{
      "generated_at" => "2026-12-14T08:00:00Z",
      "total_active" => 12,
      "pending_signals" => [%{"id" => "s1"}],
      "stalled" => [%{"id" => "a1"}, %{"id" => "a2"}]
    }

    test "is a task create whose title is only the decisions it asks for" do
      event = DigestHandler.gtd_digest_event(@digest, "t1", "u1")
      assert event["event"] == "gtd.task.create"
      assert event["payload"]["title"] == "Review 1 signal(s) · 2 application(s) stalled"
    end

    test "the description carries the standing counts" do
      payload = DigestHandler.gtd_digest_event(@digest, "t1", "u1")["payload"]
      assert payload["description"] =~ "12 application(s) active"
      assert payload["labels"] == ["job_digest"]
      assert payload["source_metadata"]["signals"] == 1
      assert payload["source_metadata"]["stalled"] == 2
    end

    test "a digest with nothing to decide has no title asking for anything" do
      assert DigestHandler.gtd_digest_title(0, 5) == "5 application(s) stalled"
      assert DigestHandler.gtd_digest_title(3, 0) == "Review 3 signal(s)"
      assert DigestHandler.gtd_digest_title(0, 0) == "Job search review"
    end
  end
end
