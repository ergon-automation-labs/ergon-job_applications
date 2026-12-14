defmodule BotArmyJobApplications.Ingestion.SalaryTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Ingestion.Salary

  describe "extract/1" do
    test "reads the escaped pay block a Greenhouse description carries" do
      # Copied from Datadog's board: the range arrives as escaped HTML, with the
      # dash written as `&mdash;`. 215 of its 405 open roles state one.
      html = """
      &lt;div class=&quot;pay-range&quot;&gt;&lt;span&gt;$119,000&lt;/span&gt;
      &lt;span class=&quot;divider&quot;&gt;&amp;mdash;&lt;/span&gt;&lt;span&gt;$168,000&lt;/span&gt;
      """

      assert Salary.extract(html) == %{
               "min" => 119_000,
               "max" => 168_000,
               "currency" => "USD",
               "interval" => "year"
             }
    end

    test "reads a range written with K" do
      assert %{"min" => 220_000, "max" => 300_000, "interval" => "year"} =
               Salary.extract("Compensation: $220K – $300K • Offers Equity")
    end

    test "reads a range written with word separators" do
      assert %{"min" => 180_000, "max" => 240_000} =
               Salary.extract("The base pay range is $180,000 to $240,000 per year.")
    end

    test "reads a bare thousands range as annual, not as dollars per year" do
      # "$180 – $250" is the same range as "$180K – $250K". Reading it as
      # 180 dollars a year would be worse than not reading it.
      assert %{"min" => 180_000, "max" => 250_000, "interval" => "year"} =
               Salary.extract("Base salary $180 – $250, depending on level.")
    end

    test "does not promote an hourly rate into an annual salary" do
      assert %{"min" => 65, "max" => 95, "interval" => "hour"} =
               Salary.extract("Contract rate: $65 - $95 / hour, 20 hrs/week.")
    end

    test "a range too small to be a salary is not measured, not zero" do
      # A signing bonus, a per-diem, or a typo. "Not measured" is the answer
      # that keeps a shortlist from claiming a $5,000 a year role.
      assert Salary.extract("Relocation stipend of $5,000 - $10,000.") == nil
    end

    test "an inverted range is refused" do
      assert Salary.extract("$300,000 - $200,000") == nil
    end

    test "no range means nil" do
      assert Salary.extract("Competitive compensation and equity.") == nil
      assert Salary.extract("") == nil
      assert Salary.extract(nil) == nil
    end

    test "the first readable range wins" do
      text = "Level 2: $120,000 - $150,000. Level 4: $200,000 - $260,000."
      assert %{"min" => 120_000, "max" => 150_000} = Salary.extract(text)
    end

    test "a non-USD range keeps its currency" do
      assert %{"currency" => "GBP"} = Salary.extract("£90,000 - £120,000")
    end
  end

  describe "from_compensation/1" do
    # Shaped like Modal's Ashby payload, trimmed to the fields that matter.
    @ashby %{
      "compensationTierSummary" => "$220K – $300K • Offers Equity",
      "compensationTiers" => [
        %{
          "tierSummary" => "$220K – $300K",
          "components" => [
            %{
              "compensationType" => "EquityPercentage",
              "interval" => "NONE",
              "minValue" => nil,
              "maxValue" => nil
            },
            %{
              "compensationType" => "Salary",
              "interval" => "YEAR",
              "currencyCode" => "USD",
              "minValue" => 220_000,
              "maxValue" => 300_000
            }
          ]
        }
      ]
    }

    test "reads the structured salary component" do
      assert Salary.from_compensation(@ashby) == %{
               "min" => 220_000,
               "max" => 300_000,
               "currency" => "USD",
               "interval" => "year"
             }
    end

    test "falls back to the summary when only prose is published" do
      assert %{"min" => 150_000, "max" => 190_000} =
               Salary.from_compensation(%{"compensationTierSummary" => "$150K - $190K"})
    end

    test "a board that publishes no pay is unmeasured" do
      assert Salary.from_compensation(nil) == nil
      assert Salary.from_compensation(%{}) == nil
      assert Salary.from_compensation(%{"compensationTiers" => []}) == nil
    end
  end
end
