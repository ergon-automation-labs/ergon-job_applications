defmodule BotArmyJobApplications.RadarContractTest do
  @moduledoc """
  The radar's two contracts, asserted without a broker, an LLM or a database.

  1. A listing is worth translating on its own pain-marker score, not on whether
     a resume happens to exist.
  2. Every subject the registry advertises has a subscription behind it.
  """

  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Handlers.RecommendationHandler
  alias BotArmyJobApplications.NATS.Consumer
  alias BotArmyJobApplications.NATS.Publisher

  describe "high_signal?/1" do
    test "a listing whose pain markers clear the threshold is high signal" do
      assert RecommendationHandler.high_signal?(%{"sieve_score" => 10})
      assert RecommendationHandler.high_signal?(%{"sieve_score" => 7})
    end

    test "below the threshold is not high signal" do
      refute RecommendationHandler.high_signal?(%{"sieve_score" => 6})
      refute RecommendationHandler.high_signal?(%{"sieve_score" => 0})
      refute RecommendationHandler.high_signal?(%{"sieve_score" => -1})
    end

    test "a missing score is not high signal, and neither is a string one" do
      refute RecommendationHandler.high_signal?(%{})
      refute RecommendationHandler.high_signal?(%{"sieve_score" => nil})
      refute RecommendationHandler.high_signal?(%{"sieve_score" => "8"})
      refute RecommendationHandler.high_signal?(%{"sieve_score" => 8.0})
    end
  end

  describe "translate_if_high_signal/2" do
    test "a low-signal listing does nothing, with no resume store lookup" do
      assert :ok =
               RecommendationHandler.translate_if_high_signal(
                 %{"id" => Ecto.UUID.generate(), "sieve_score" => 3},
                 Ecto.UUID.generate()
               )
    end
  end

  describe "translation budget" do
    test "the LLM budget exceeds the latency measured on the local provider" do
      # The same prompt answered in 60.8 s on mini's local_ollama (2026-12-11).
      # The library default is 10 s, which is how "every listing timed out"
      # happened while the model was still writing.
      assert BotArmyJobApplications.ParadigmTranslator.request_timeout_ms() > 60_000
    end
  end

  describe "decode_reply/1 — the shape llm.request.chat actually sends" do
    @translation %{
      "detected_pain" => ["Manual deployments"],
      "mapped_patterns" => ["Blackboard-based shared memory"],
      "paradigm_match" => "The role is a Sovereign Architect in disguise.",
      "attack_plan" => %{"hook" => "h", "solution" => "s", "decree" => "d"}
    }

    # Captured from the running bot on 2026-12-11: no `ok` key, and the whole
    # translation inside `content` as a JSON string.
    defp live_reply(content) do
      %{
        "cache_hit" => false,
        "content" => content,
        "execution" => "local",
        "lane" => "interactive",
        "latency_ms" => 3125,
        "model_used" => "sorc/qwen3.5-uncensored:2b",
        "provider" => "local_ollama",
        "request_id" => "b5108cc8",
        "response_type" => "chat",
        "tokens" => %{"input" => 431, "output" => 240}
      }
    end

    test "a reply with no `ok` key is a translation, not a crash" do
      reply = live_reply(Jason.encode!(@translation))
      assert {:ok, decoded} = BotArmyJobApplications.ParadigmTranslator.decode_reply(reply)
      assert decoded["paradigm_match"] == @translation["paradigm_match"]
    end

    test "a fenced answer is still the answer" do
      fenced = "Here is the plan:\n```json\n" <> Jason.encode!(@translation) <> "\n```"

      assert {:ok, decoded} =
               BotArmyJobApplications.ParadigmTranslator.decode_reply(live_reply(fenced))

      assert decoded["attack_plan"]["decree"] == "d"
    end

    test "an explicit error from the door stays an error" do
      assert {:error, "circuit_open"} =
               BotArmyJobApplications.ParadigmTranslator.decode_reply(%{
                 "ok" => false,
                 "error" => "circuit_open"
               })
    end

    test "content with no JSON is an error, not a translation that says error" do
      assert {:error, :unparseable_reply} =
               BotArmyJobApplications.ParadigmTranslator.decode_reply(
                 live_reply("I cannot help.")
               )
    end

    test "an empty reply is an error" do
      assert {:error, :empty_reply} =
               BotArmyJobApplications.ParadigmTranslator.decode_reply(%{"latency_ms" => 5})
    end
  end

  describe "synthesis_plan/2 — what a Synthesize click does" do
    @unsynthesized %{"id" => "l1", "paradigm_translation" => nil, "synthesized_at" => nil}
    @synthesized %{
      "id" => "l2",
      "paradigm_translation" => %{"paradigm_match" => "x"},
      "synthesized_at" => "2026-12-11T21:17:18"
    }

    test "an existing answer is kept, because re-running costs 3-60 s" do
      assert {:already_synthesized, "2026-12-11T21:17:18"} =
               RecommendationHandler.synthesis_plan(@synthesized, false)
    end

    test "force: true re-runs even when an answer exists" do
      assert :start = RecommendationHandler.synthesis_plan(@synthesized, true)
    end

    test "an empty translation map is not an answer" do
      listing = %{"paradigm_translation" => %{}, "synthesized_at" => nil}
      assert :start = RecommendationHandler.synthesis_plan(listing, false)
    end

    test "a listing with no translation starts" do
      assert :start = RecommendationHandler.synthesis_plan(@unsynthesized, false)
    end

    test "the module the synthesize path calls exists" do
      # 0.2.108 called a bare `ParadigmTranslator`, which compiles to
      # `Elixir.ParadigmTranslator` — a module that does not exist. The compile
      # warning was ignored, the door answered `status: "started"`, and the task
      # then raised. Assert the seam, not the provider.
      assert Code.ensure_loaded?(RecommendationHandler.translator_module()),
             "#{inspect(RecommendationHandler.translator_module())} is not a loaded module"

      assert function_exported?(RecommendationHandler.translator_module(), :translate, 1)
    end
  end

  describe "translation_event/3 — the completion reader's shape" do
    test "carries the listing id, the score and the plan on the documented subject" do
      event =
        RecommendationHandler.translation_event(
          %{"id" => "l1", "company" => "Acme", "role_title" => "PE", "sieve_score" => 9},
          %{"paradigm_match" => "y"},
          "t1"
        )

      assert event["event"] == "job.listing.synthesized"
      assert event["payload"]["listing_id"] == "l1"
      assert event["payload"]["sieve_score"] == 9
      assert event["payload"]["paradigm_translation"]["paradigm_match"] == "y"

      assert Publisher.derive_subject("job.listing.synthesized") ==
               "events.job.listing.synthesized"
    end
  end

  describe "sovereign_signal_event/3 — the GTD door's shape" do
    @listing %{
      "id" => "83a5afaa-a7c8-4df8-80dd-50f47cf992fb",
      "company" => "Acme",
      "role_title" => "Platform Engineer",
      "jd_url" => "https://example.com/jobs/1"
    }

    @translation %{
      "paradigm_match" => "A Sovereign Architect in disguise",
      "detected_pain" => ["Manual deploys", "No runbooks"],
      "attack_plan" => %{"hook" => "h", "solution" => "s", "decree" => "d"}
    }

    defp signal, do: RecommendationHandler.sovereign_signal_event(@listing, @translation, "t1")

    test "creates a task rather than a note for a parser" do
      assert signal()["event"] == "gtd.task.create"
      assert Publisher.derive_subject("gtd.task.create") == "gtd.task.create"
    end

    test "carries a title the producer composed, naming the company and the role" do
      title = signal()["payload"]["title"]
      assert title == "Sovereign signal: Acme — Platform Engineer"
      refute Map.has_key?(signal()["payload"], "raw_text")
    end

    test "the description states the match, the pain, the plan and the job page" do
      description = signal()["payload"]["description"]
      assert description =~ "Match: A Sovereign Architect in disguise"
      assert description =~ "Detected pain: Manual deploys, No runbooks"
      assert description =~ "Hook: h"
      assert description =~ "Solution: s"
      assert description =~ "Decree: d"
      assert description =~ "https://example.com/jobs/1"
    end

    test "lands in the inbox, under the signal's own source" do
      payload = signal()["payload"]
      assert payload["status"] == "inbox"
      assert payload["project_id"] == "_inbox"
      assert payload["labels"] == ["job_sovereign_signal"]
      assert payload["source"] == "sovereign_signal"
    end

    test "triggered_by is a member of the envelope enum" do
      assert signal()["triggered_by"] == "job_bot"
    end

    test "keeps the plan and the listing id for the reader" do
      metadata = signal()["payload"]["source_metadata"]
      assert metadata["listing_id"] == @listing["id"]
      assert metadata["company"] == "Acme"
      assert metadata["role"] == "Platform Engineer"
      assert metadata["attack_plan"]["decree"] == "d"
      assert metadata["detected_pain"] == ["Manual deploys", "No runbooks"]
    end

    test "a translation with no plan or pains still produces a task body" do
      description =
        RecommendationHandler.sovereign_signal_description(@listing, %{
          "paradigm_match" => "m"
        })

      assert description == "Match: m\nhttps://example.com/jobs/1"
    end
  end

  describe "gtd_task_event/6 — a scored recommendation's task" do
    @scored %{
      "id" => "83a5afaa-a7c8-4df8-80dd-50f47cf992fb",
      "company" => "Cohere",
      "role_title" => "Staff Engineer",
      "jd_url" => "https://example.com/cohere"
    }

    defp recommendation,
      do: RecommendationHandler.gtd_task_event(@scored, 0.842, "Strong fit", "r1", "t1", "u1")

    test "creates a task with a title carrying the score" do
      assert recommendation()["event"] == "gtd.task.create"
      assert recommendation()["payload"]["title"] == "Job match: Cohere — Staff Engineer (84%)"
    end

    test "the description is the model's reason then the job page" do
      assert recommendation()["payload"]["description"] ==
               "Strong fit\nhttps://example.com/cohere"
    end

    test "a listing with no url gets the reason alone, and no reason gets the url" do
      no_url = Map.put(@scored, "jd_url", nil)

      assert RecommendationHandler.gtd_task_description(no_url, "Strong fit") == "Strong fit"

      assert RecommendationHandler.gtd_task_description(@scored, nil) ==
               "https://example.com/cohere"
    end

    test "keeps the resume and the score for traceability" do
      metadata = recommendation()["payload"]["source_metadata"]
      assert metadata["listing_id"] == @scored["id"]
      assert metadata["resume_id"] == "r1"
      assert metadata["score"] == 0.842
      assert recommendation()["payload"]["labels"] == ["job_recommendation"]
    end
  end

  describe "registry and subscriptions" do
    test "every advertised subject is actually subscribed to" do
      subscribed = Consumer.subscriptions_list()

      for %{subject: subject} <- Consumer.subjects() do
        assert subject in subscribed,
               "#{subject} is advertised to the registry but nothing subscribes to it"
      end
    end

    test "the list has no duplicates" do
      subscribed = Consumer.subscriptions_list()
      assert length(subscribed) == length(Enum.uniq(subscribed))
    end

    test "request/reply doors are subscribed, not only advertised" do
      subscribed = Consumer.subscriptions_list()
      assert "job.listing.get" in subscribed
      assert "job.listings.list" in subscribed
    end
  end

  describe "the version the health door reports" do
    test "comes from the application, not from a stale literal" do
      # The child spec used to pass `version: "0.2.55"`, which no running
      # release had for 54 versions, so a deploy could not be proven from
      # `bot.job_applications.health`.
      assert BotArmyJobApplications.Application.app_version() ==
               Mix.Project.config()[:version]
    end
  end

  describe "the boards pillar the salt state reads" do
    test "is nested where the state looks for it" do
      # `salt['pillar.get']('job_applications:ingestion_boards', [])` is a
      # top-level key. The generator emitted `bot_army: job_applications:` into
      # `salt/pillar/`, which is not a pillar root, so boards never reached a
      # bot on mini.
      yaml =
        Mix.Tasks.JobApplications.SyncBoardsToSalt.generate_yaml_pillar([
          {"Anthropic", "anthropic", "greenhouse"}
        ])

      assert String.contains?(yaml, "\njob_applications:\n")
      refute String.contains?(yaml, "bot_army:")
      assert String.contains?(yaml, "ingestion_boards:")
      assert String.contains?(yaml, "board_token: anthropic")
    end
  end
end
