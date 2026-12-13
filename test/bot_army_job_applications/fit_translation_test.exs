defmodule BotArmyJobApplications.FitTranslationTest do
  use ExUnit.Case, async: true
  @moduletag :handlers

  alias BotArmyJobApplications.Handlers.RecommendationHandler
  alias BotArmyJobApplications.ParadigmTranslator
  alias BotArmyJobApplications.Scoring.Profile

  defp profile do
    %Profile{
      skills: ["kubernetes", "terraform", "prometheus"],
      families: ["platform", "sre"],
      seniority: 3
    }
  end

  describe "fit_qualifies?/2" do
    test "a listing at the radar threshold qualifies when nothing is stored" do
      assert RecommendationHandler.fit_qualifies?(%{"fit_score" => 7}, %{})
    end

    test "a listing below the threshold does not qualify" do
      refute RecommendationHandler.fit_qualifies?(%{"fit_score" => 6}, %{})
    end

    test "a listing that was never scored does not qualify" do
      refute RecommendationHandler.fit_qualifies?(%{"fit_score" => nil}, %{})
      refute RecommendationHandler.fit_qualifies?(%{}, %{})
    end

    test "a float score is not treated as a score" do
      refute RecommendationHandler.fit_qualifies?(%{"fit_score" => 8.0}, %{})
    end

    test "a listing that already has a fit translation does not qualify again" do
      stored = %{"fit" => %{"hook" => "already written"}}
      refute RecommendationHandler.fit_qualifies?(%{"fit_score" => 9}, stored)
    end

    test "a sovereign translation alone does not block the fit one" do
      stored = %{"attack_plan" => %{"hook" => "sovereign"}}
      assert RecommendationHandler.fit_qualifies?(%{"fit_score" => 9}, stored)
    end
  end

  describe "build_fit_prompt/2" do
    setup do
      listing = %{
        "company" => "Example Co",
        "role_title" => "Site Reliability Engineer",
        "jd_text" => "Run Kubernetes clusters and own on-call for the platform."
      }

      %{prompt: ParadigmTranslator.build_fit_prompt(listing, profile())}
    end

    test "uses the fit voice, not the sovereign framing", %{prompt: prompt} do
      assert prompt =~ "plain-spoken hiring advisor"
      refute prompt =~ "Sovereign"
      refute prompt =~ "Attack Plan"
      refute prompt =~ "Decree"
    end

    test "gives the model the posting and the resume facts it may cite", %{prompt: prompt} do
      assert prompt =~ "Site Reliability Engineer"
      assert prompt =~ "Run Kubernetes clusters"
      assert prompt =~ "kubernetes, terraform, prometheus"
      assert prompt =~ "platform, sre"
    end

    test "asks for the same JSON keys the page already draws", %{prompt: prompt} do
      for key <- ["detected_pain", "mapped_patterns", "paradigm_match", "attack_plan"] do
        assert prompt =~ key
      end
    end

    test "holds the fleet to one person's project, with no invented metrics", %{prompt: prompt} do
      assert prompt =~ "one person"
      assert prompt =~ "Do not add metrics"
    end

    test "a skill name is not described, and first-person work claims are barred", %{prompt: prompt} do
      assert prompt =~ "A skill in the list is only a name"
      assert prompt =~ "Do not write first-person claims"
    end

    test "matches come verbatim from the skills list, not stretched", %{prompt: prompt} do
      assert prompt =~ "copied verbatim from the skills list"
      assert prompt =~ "say so in paradigm_match"
    end

    test "scale words are not applied to the candidate's own work", %{prompt: prompt} do
      assert prompt =~ "global, large-scale, production or enterprise"
    end
  end

  describe "fit_problems/1" do
    defp clean do
      %{
        "detected_pain" => ["Needs on-call rotations for Terraform and Kubernetes"],
        "mapped_patterns" => ["kubernetes", "terraform"],
        "paradigm_match" => "The resume names Kubernetes and Terraform; it does not name AWS.",
        "attack_plan" => %{
          "hook" => "Your on-call rotation needs a second pair of hands on Terraform.",
          "solution" => "Bring the Kubernetes work named on the resume.",
          "decree" => "Ask which cluster the on-call rotation covers first."
        }
      }
    end

    test "a plain, complete translation has no problems" do
      assert ParadigmTranslator.fit_problems(clean()) == []
    end

    test "a missing attack plan is a problem" do
      assert ParadigmTranslator.fit_problems(Map.delete(clean(), "attack_plan")) == [
               :attack_plan_incomplete
             ]
    end

    test "a blank attack-plan field is a problem" do
      plan = Map.put(clean()["attack_plan"], "decree", "   ")
      assert :attack_plan_incomplete in ParadigmTranslator.fit_problems(%{clean() | "attack_plan" => plan})
    end

    test "team membership and first-person work are caught in the attack plan" do
      plan = %{clean()["attack_plan"] | "solution" => "Our team has built this; I've been running it."}
      problems = ParadigmTranslator.fit_problems(%{clean() | "attack_plan" => plan})

      assert {:claim, "our team"} in problems
      assert {:claim, "i've "} in problems
    end

    test "overclaiming words in paradigm_match are caught" do
      problems =
        ParadigmTranslator.fit_problems(%{
          clean()
          | "paradigm_match" => "The candidate is uniquely qualified and runs globally."
        })

      assert {:claim, "uniquely"} in problems
      assert {:claim, "globally"} in problems
    end

    test "the posting's own words in detected_pain are not scanned" do
      translation = %{
        clean()
        | "detected_pain" => ["The team runs massive enterprise production systems"]
      }

      assert ParadigmTranslator.fit_problems(translation) == []
    end

    test "a non-map reply is a problem, not a crash" do
      assert ParadigmTranslator.fit_problems("oops") == [:not_a_map]
    end
  end

  describe "fit_problems/1 word list" do
    test "expertise and possesses are not treated as overclaims" do
      translation = %{
        "paradigm_match" => "The candidate has expertise in Kubernetes and possesses Terraform skills.",
        "attack_plan" => %{"hook" => "h", "solution" => "s", "decree" => "d"}
      }

      assert ParadigmTranslator.fit_problems(translation) == []
    end
  end
end
