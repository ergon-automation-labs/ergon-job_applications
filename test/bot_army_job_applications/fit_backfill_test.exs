defmodule BotArmyJobApplications.FitBackfillTest do
  use ExUnit.Case, async: false
  @moduletag :handlers

  import Mox

  alias BotArmyJobApplications.Handlers.RecommendationHandler

  setup :verify_on_exit!

  test "an empty store has nothing to translate" do
    expect(BotArmyJobApplications.ListingStoreMock, :list, fn _tenant, _opts -> {:ok, []} end)

    assert RecommendationHandler.fit_backfill("00000000-0000-0000-0000-000000000001", 10, false) ==
             0
  end

  test "a store that cannot list answers zero instead of crashing the task" do
    expect(BotArmyJobApplications.ListingStoreMock, :list, fn _tenant, _opts ->
      {:error, :unavailable}
    end)

    assert RecommendationHandler.fit_backfill("00000000-0000-0000-0000-000000000001", 10, false) ==
             0
  end
end
