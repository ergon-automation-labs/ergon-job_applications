defmodule BotArmyJobApplications.RankingHandlerTest do
  use ExUnit.Case, async: true
  @moduletag :handlers

  alias BotArmyJobApplications.Handlers.RankingHandler

  describe "store_rows/1" do
    # This is where the ranking page died: the store answers `{:ok, apps}`, the
    # tuple went to `Ranking.rank/1`, and the `ArgumentError: not a list` became
    # `job.error` — the page's only number was an error.
    test "unwraps the store's ok tuple" do
      assert {:ok, [%{"id" => "1"}]} = RankingHandler.store_rows({:ok, [%{"id" => "1"}]})
    end

    test "accepts a bare list" do
      assert {:ok, []} = RankingHandler.store_rows([])
    end

    test "passes an error through" do
      assert {:error, :database_error} =
               RankingHandler.store_rows({:error, :database_error})
    end

    test "names an unexpected reply instead of raising on it" do
      assert {:error, {:unexpected_store_reply, :not_found}} =
               RankingHandler.store_rows(:not_found)
    end
  end
end
