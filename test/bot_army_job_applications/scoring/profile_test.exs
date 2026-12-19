defmodule BotArmyJobApplications.Scoring.ProfileTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Scoring.Profile

  @fixture Path.expand("../../fixtures/resume_sample.md", __DIR__)

  defp sample, do: File.read!(@fixture)

  describe "from_markdown/1" do
    test "reads skills out of the resume's own table" do
      assert {:ok, profile} = Profile.from_markdown(sample())

      for skill <- [
            "kubernetes",
            "aws",
            "terraform",
            "prometheus",
            "datadog",
            "elixir",
            "nats jetstream"
          ] do
        assert skill in profile.skills, "expected #{inspect(skill)} in #{inspect(profile.skills)}"
      end

      # A parenthesised list is one skill group, not fragments of it.
      refute Enum.any?(profile.skills, &(&1 =~ ~r/[()]/))
    end

    test "lowercases skills and drops the qualifier in parentheses" do
      assert {:ok, profile} = Profile.from_markdown(sample())

      assert "rust" in profile.skills
      refute "rust (learning)" in profile.skills
      assert Enum.all?(profile.skills, &(&1 == String.downcase(&1)))
    end

    test "does not treat ambiguous two-letter tokens as skills" do
      assert {:ok, profile} = Profile.from_markdown(sample())

      # "go" would match "go-to-market" and "on-going"; a match that is not a
      # signal should not add a point.
      for ambiguous <- ~w(go r c ai ml) do
        refute Enum.any?(profile.patterns, fn {skill, _} -> skill == ambiguous end)
      end
    end

    test "role families come from the resume's own phrasing" do
      assert {:ok, profile} = Profile.from_markdown(sample())

      assert "platform" in profile.families
      assert "site reliability" in profile.families
      assert "agentic" in profile.families
    end

    test "seniority is read from the level words in the resume" do
      assert {:ok, profile} = Profile.from_markdown(sample())
      assert profile.seniority == 3

      assert {:ok, junior} =
               Profile.from_markdown("# Person\n\n## Experience\n\n### Engineer\n")

      assert junior.seniority == 2
    end

    test "empty markdown is an error, not an empty profile" do
      assert Profile.from_markdown("   \n\n") == {:error, :no_readable_resume}
    end
  end

  describe "from_markdowns/1" do
    test "a resume set is the union of its resumes" do
      other = """
      # Second framing

      | Category | Technologies |
      |---|---|
      | **Platform** | Nomad, Consul |
      """

      assert {:ok, profile} =
               Profile.from_markdowns([{"a.md", sample()}, {"b.md", other}])

      assert "nomad" in profile.skills
      assert "terraform" in profile.skills
      assert profile.sources == ["a.md", "b.md"]
    end

    test "unreadable documents are skipped, not fatal" do
      assert {:ok, profile} =
               Profile.from_markdowns([{"a.md", ""}, {"b.md", sample()}])

      assert profile.sources == ["b.md"]
    end

    test "no readable document is an error" do
      assert Profile.from_markdowns([{"a.md", ""}]) == {:error, :no_readable_resume}
      assert Profile.from_markdowns([]) == {:error, :no_readable_resume}
    end
  end

  describe "families_in/1" do
    test "a title can belong to more than one family" do
      assert "site reliability" in Profile.families_in("Staff Site Reliability Engineer")
      assert "platform" in Profile.families_in("Staff Platform Engineer, Site Reliability")
    end

    test "developer experience, observability and forward-deployed titles are families" do
      assert "developer experience" in Profile.families_in("Senior AI Enablement Engineer")

      assert "developer experience" in Profile.families_in(
               "Staff Developer Productivity Engineer"
             )

      assert "observability" in Profile.families_in("Senior Observability Engineer")
      assert "forward deployed" in Profile.families_in("Forward-Deployed Engineer, AI")
      assert "forward deployed" in Profile.families_in("Solutions Engineer")
    end

    test "a family the resume never names is not covered" do
      assert {:ok, profile} = Profile.from_markdown(sample())

      refute "forward deployed" in profile.families
    end

    test "a resume that says forward-deployed covers that family" do
      assert {:ok, profile} =
               Profile.from_markdown("## Forward-Deployed Engineer\n\nCustomer-facing work.\n")

      assert "forward deployed" in profile.families
    end

    test "an unrelated title belongs to none" do
      assert Profile.families_in("Account Executive, Mid-Market") == []
    end
  end
end
