defmodule BotArmyJobApplications.Ingestion.WorkerTickTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Ingestion.Worker

  @six_hours 6 * 60 * 60 * 1000

  describe "first_tick_delay_ms/2" do
    test "fetches shortly after boot when there is work" do
      # The interval used to be measured from boot, so a bot deployed more often
      # than the interval never fetched. This delay is the difference between a
      # feed that starts and a timer that keeps being reset.
      assert Worker.first_tick_delay_ms(@six_hours, 12) == 30_000
    end

    test "does not exceed an interval shorter than the boot delay" do
      assert Worker.first_tick_delay_ms(5_000, 3) == 5_000
    end

    test "never schedules a run for a disabled worker" do
      assert Worker.first_tick_delay_ms(0, 12) == nil
      assert Worker.first_tick_delay_ms(-1, 12) == nil
    end

    test "never schedules a fetch when there is nothing to fetch" do
      # mini logged this line every boot for months; a timer that fires for zero
      # boards is a log line pretending to be work.
      assert Worker.first_tick_delay_ms(@six_hours, 0) == nil
    end
  end

  describe "fetch_budget_ms/0" do
    test "one hung board cannot wedge the worker forever" do
      # The fetch used to run inline in the GenServer callback, so a board that
      # never answered meant: no completion log, no next tick, healthy process.
      budget = Worker.fetch_budget_ms()
      assert is_integer(budget) and budget > 0
      assert budget <= 600_000
    end
  end

  describe "fetch_with_budget/4 progress" do
    alias BotArmyLibraryRuntime.Progress

    setup do
      Progress.clear()
      on_exit(&Progress.clear/0)
    end

    defp ingestion do
      case Progress.snapshot() do
        nil -> nil
        snap -> snap["workers"]["ingestion"]
      end
    end

    test "a cycle that finishes inside the budget is progress, on the interval's cadence" do
      assert Worker.fetch_with_budget([:board], @six_hours, fn _ -> [[]] end, 1_000) == [[]]
      assert ingestion()["cadence_seconds"] == 21_600
      assert ingestion()["last_progress_at"]
    end

    test "a cycle the budget kills is not progress" do
      assert Worker.fetch_with_budget([:board], @six_hours, fn _ -> Process.sleep(500) end, 20) ==
               []

      assert ingestion() == nil
    end

    test "no boards configured is not progress" do
      assert Worker.fetch_with_budget([], @six_hours) == []
      assert ingestion() == nil
    end

    test "a manual-only worker (interval 0) touches without declaring a cadence" do
      Worker.fetch_with_budget([:board], 0, fn _ -> [] end, 1_000)
      refute Map.has_key?(ingestion(), "cadence_seconds")
    end
  end
end
