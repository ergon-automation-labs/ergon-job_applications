defmodule BotArmyJobApplications.NATS.ListOptionsTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.NATS.Consumer

  @max BotArmyJobApplications.Feed.max_limit()

  describe "list_options/1" do
    test "an enveloped request pages like a bare one" do
      # The door unwrapped `payload` for the shortlist and the backfill but not
      # for paging, so an enveloped call answered page one forever while the
      # reply still reported `total: 3588`. Twenty-six pages of a 2,500-row radar
      # were the same hundred rows repeated.
      bare = Jason.encode!(%{"offset" => 200, "limit" => 100})

      enveloped =
        Jason.encode!(%{
          "event" => "job.listings.list",
          "payload" => %{"offset" => 200, "limit" => 100}
        })

      assert Consumer.list_options(bare) == Consumer.list_options(enveloped)
      assert {offset, 100, "date", nil} = Consumer.list_options(enveloped)
      assert offset == 200
    end

    test "the sort and the score floor travel the same way" do
      body =
        Jason.encode!(%{
          "payload" => %{"offset" => 0, "limit" => 10, "sort_by" => "score", "min_score" => 6}
        })

      assert Consumer.list_options(body) == {0, 10, "score", 6}
    end

    test "no body is page one of the default feed" do
      assert Consumer.list_options("not json") == {0, @max, "date", nil}
      assert Consumer.list_options(Jason.encode!(%{})) == {0, @max, "date", nil}
    end

    test "a limit the feed cannot serve is clamped, not passed through" do
      assert {_, limit, _, _} = Consumer.list_options(Jason.encode!(%{"limit" => 100_000}))
      assert limit == @max
    end
  end
end
