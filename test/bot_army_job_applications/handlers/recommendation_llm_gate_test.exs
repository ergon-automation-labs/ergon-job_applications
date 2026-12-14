defmodule BotArmyJobApplications.Handlers.RecommendationLlmGateTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Handlers.RecommendationHandler

  describe "llm_scoring_worthwhile?/1" do
    test "a listing the local ranking rejected is not sent to a model" do
      # A twelve-board fetch is ~2,500 listings, and the ingest path fired one
      # LLM recommendation request per new listing. Most of them scored 1.6 out
      # of 10 against the resume in PARA: the local ranking had already answered.
      refute RecommendationHandler.llm_scoring_worthwhile?(%{"fit_score" => 1.6})
      refute RecommendationHandler.llm_scoring_worthwhile?(%{"fit_score" => 6})
    end

    test "a strong local fit still gets the model's second opinion" do
      assert RecommendationHandler.llm_scoring_worthwhile?(%{"fit_score" => 8})
      assert RecommendationHandler.llm_scoring_worthwhile?(%{"fit_score" => 10})
    end

    test "an unmeasured listing is sent, because no local number exists" do
      # `nil` means "not scored yet", not "scored zero": with no local verdict
      # the model is the only judge available.
      assert RecommendationHandler.llm_scoring_worthwhile?(%{"fit_score" => nil})
      assert RecommendationHandler.llm_scoring_worthwhile?(%{})
    end

    test "anything that is not a listing is not worth a request" do
      refute RecommendationHandler.llm_scoring_worthwhile?(nil)
      refute RecommendationHandler.llm_scoring_worthwhile?("listing")
    end
  end
end
