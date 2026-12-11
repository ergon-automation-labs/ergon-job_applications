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
end
