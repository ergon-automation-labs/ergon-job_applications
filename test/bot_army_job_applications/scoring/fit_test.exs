defmodule BotArmyJobApplications.Scoring.FitTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Scoring.{Fit, Profile}

  @fixture Path.expand("../../fixtures/resume_sample.md", __DIR__)

  setup do
    {:ok, profile} = Profile.from_markdown(File.read!(@fixture), "fixture")
    %{profile: profile}
  end

  describe "threshold/0" do
    test "is the same 7 the ingest path calls high signal" do
      assert Fit.threshold() == 7
    end
  end

  describe "score/2" do
    test "a senior platform role naming the resume's stack clears the threshold",
         %{profile: profile} do
      listing = %{
        "role_title" => "Senior Platform Engineer",
        "jd_text" =>
          "We run Kubernetes and Terraform on AWS, with Prometheus, Grafana and " <>
            "Datadog for observability. You will own NATS JetStream.",
        "jd_tags" => ["platform", "remote"]
      }

      assert {:ok, %{score: score, reasons: reasons}} = Fit.score(listing, profile)
      assert score >= 7
      assert Enum.any?(reasons, &String.starts_with?(&1, "role: "))
      assert Enum.any?(reasons, &String.starts_with?(&1, "skills: "))
      assert Enum.any?(reasons, &String.starts_with?(&1, "seniority: "))
    end

    test "an unrelated role scores near zero", %{profile: profile} do
      listing = %{
        "role_title" => "Account Executive, Mid-Market",
        "jd_text" => "Quota carrying role selling into mid-market accounts. Salesforce."
      }

      assert {:ok, %{score: score, reasons: reasons}} = Fit.score(listing, profile)
      assert score <= 2
      refute Enum.any?(reasons, &String.starts_with?(&1, "role: "))
    end

    test "the right stack at the wrong level does not clear the threshold",
         %{profile: profile} do
      listing = %{
        "role_title" => "Junior Platform Engineer",
        "jd_text" => "Kubernetes, Terraform, AWS."
      }

      assert {:ok, %{score: score, reasons: reasons}} = Fit.score(listing, profile)
      assert score < 7
      assert Enum.any?(reasons, &String.contains?(&1, "below"))
    end

    test "an internship is a different job, not a weak match", %{profile: profile} do
      listing = %{
        "role_title" => "Platform Engineering Intern",
        "jd_text" => "Kubernetes, Terraform, AWS."
      }

      assert {:ok, %{score: score, reasons: reasons}} = Fit.score(listing, profile)
      assert score <= 1
      assert "penalty: internship-level role" in reasons
    end

    test "a clearance requirement is subtracted", %{profile: profile} do
      listing = %{
        "role_title" => "Senior Platform Engineer",
        "jd_text" => "Kubernetes, Terraform, AWS. Requires active security clearance."
      }

      assert {:ok, %{score: with_clearance, reasons: reasons}} = Fit.score(listing, profile)
      assert "penalty: clearance required" in reasons

      {:ok, %{score: without_clearance}} =
        Fit.score(%{listing | "jd_text" => "Kubernetes, Terraform, AWS."}, profile)

      assert with_clearance == max(0, without_clearance - 3)
    end

    test "two role families beat one", %{profile: profile} do
      one = %{"role_title" => "Senior Platform Engineer", "jd_text" => "Kubernetes."}

      two = %{
        "role_title" => "Staff Platform Engineer, Site Reliability",
        "jd_text" => "Kubernetes."
      }

      assert {:ok, %{score: one_score, reasons: one_reasons}} = Fit.score(one, profile)
      assert {:ok, %{score: two_score, reasons: two_reasons}} = Fit.score(two, profile)

      assert two_score > one_score
      assert Enum.any?(two_reasons, &String.contains?(&1, ","))
      assert Enum.any?(one_reasons, &String.contains?(&1, "role: platform"))
    end

    test "the score is bounded to 0..10", %{profile: profile} do
      everything = %{
        "role_title" => "Staff Principal Platform / Site Reliability Engineer",
        "jd_text" =>
          Enum.join(
            ~w(kubernetes aws terraform saltstack prometheus grafana datadog elixir \
               natsjetstream nats python typescript),
            " "
          )
      }

      assert {:ok, %{score: score}} = Fit.score(everything, profile)
      assert score <= 10
      assert score >= 0
    end

    test "a listing with no title and no body scores without crashing", %{profile: profile} do
      assert {:ok, %{score: score, reasons: reasons}} = Fit.score(%{}, profile)
      assert score <= 1
      assert is_list(reasons)
    end

    test "matching is case-insensitive and boundary-aware", %{profile: profile} do
      upper = %{
        "role_title" => "Senior Platform Engineer",
        "jd_text" => "TERRAFORM and KUBERNETES"
      }

      lower = %{
        "role_title" => "Senior Platform Engineer",
        "jd_text" => "terraform and kubernetes"
      }

      assert {:ok, %{score: same}} = Fit.score(upper, profile)
      assert {:ok, %{score: other}} = Fit.score(lower, profile)
      assert same == other

      # "aws" inside "laws" is not AWS.
      assert {:ok, %{reasons: reasons}} =
               Fit.score(%{"role_title" => "Counsel", "jd_text" => "advises on laws"}, profile)

      refute Enum.any?(reasons, &String.contains?(&1, "skills:"))
    end

    test "tags in either shape are part of the comparison text", %{profile: profile} do
      listing = %{
        "role_title" => "Engineer",
        "jd_tags" => [%{"name" => "Kubernetes"}, "Terraform"]
      }

      assert {:ok, %{reasons: reasons}} = Fit.score(listing, profile)
      assert Enum.any?(reasons, &String.contains?(&1, "kubernetes"))
    end
  end
end
