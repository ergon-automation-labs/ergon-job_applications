defmodule BotArmyJobApplications.ResumeComposerTest do
  use ExUnit.Case
  @moduletag :core
  doctest BotArmyJobApplications.ResumeComposer

  describe "compose/2" do
    setup do
      resume = %{
        "identity" => %{
          "name" => "John Doe",
          "summary" => "Experienced engineer",
          "summary_variants" => %{
            "platform" => "Platform engineer with 5+ years experience",
            "sre" => "SRE specialist with focus on reliability",
            "ai_tooling" => "AI tooling expert"
          }
        },
        "roles" => [
          %{
            "title" => "Senior Engineer",
            "company" => "TechCorp",
            "bullets" => [
              %{
                "text" => "Built scalable platform",
                "tags" => ["platform", "architecture"],
                "strength" => "strong"
              },
              %{
                "text" => "Managed Kubernetes clusters",
                "tags" => ["kubernetes", "devops"],
                "strength" => "strong"
              },
              %{
                "text" => "Mentored junior engineers",
                "tags" => ["leadership"],
                "strength" => "medium"
              }
            ]
          }
        ],
        "skills" => [
          %{
            "name" => "Kubernetes",
            "tags" => ["kubernetes", "devops"],
            "proficiency" => "expert"
          },
          %{
            "name" => "Python",
            "tags" => ["python", "ai_tooling"],
            "proficiency" => "expert"
          },
          %{
            "name" => "Writing",
            "tags" => ["communication"],
            "proficiency" => "proficient"
          }
        ]
      }

      {:ok, resume: resume}
    end

    test "composes resume for JD with matching tags", %{resume: resume} do
      jd_tags = ["platform", "kubernetes", "scalability"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      assert result["coverage_score"] > 0
      assert result["coverage_score"] <= 1.0
      assert is_list(result["roles"])
      assert is_list(result["skills"])
      assert is_binary(result["summary"])
    end

    test "scores bullets correctly", %{resume: resume} do
      jd_tags = ["platform", "kubernetes"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      # Should have roles with scored bullets
      [role | _] = result["roles"]
      assert is_list(role["bullets"])
    end

    test "filters skills by tag overlap", %{resume: resume} do
      jd_tags = ["kubernetes", "devops"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      # Should include Kubernetes skill
      skill_names = Enum.map(result["skills"], & &1["name"])
      assert "Kubernetes" in skill_names
    end

    test "excludes skills with no tag overlap", %{resume: resume} do
      jd_tags = ["random", "tags"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      # Should not include Writing skill (no matching tags)
      skill_names = Enum.map(result["skills"], & &1["name"])
      refute "Writing" in skill_names
    end

    test "selects summary variant by dominant tag", %{resume: resume} do
      jd_tags = ["platform", "architecture"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      # Should select platform variant
      assert String.contains?(result["summary"], "Platform engineer")
    end

    test "falls back to default summary when no variant matches", %{resume: resume} do
      jd_tags = ["unknown", "tags"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      # Should use default summary
      assert result["summary"] == "Experienced engineer"
    end

    test "handles empty JD tags", %{resume: resume} do
      result = BotArmyJobApplications.ResumeComposer.compose(resume, [])

      assert result["coverage_score"] == 0.0
      assert result["matched_tags_count"] == 0
    end

    test "includes matched_tags_count in result", %{resume: resume} do
      jd_tags = ["platform", "kubernetes"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      assert is_integer(result["matched_tags_count"])
      assert is_integer(result["total_tags_count"])
      assert result["total_tags_count"] == length(jd_tags)
    end
  end

  describe "a resume imported from the vault (no tags anywhere)" do
    # Imported rows carry a name, a text and nothing else: `resume_bullets.tags`
    # and `skills.tags` are null. Every one of these is what the operator saw as a
    # 0% coverage bar and a resume variant with the skills section missing.
    setup do
      resume = %{
        "identity" => %{"summary" => "Systems engineer"},
        "roles" => [
          %{
            "title" => "SRE",
            "company" => "Filevine",
            "bullets" => [
              %{"text" => "Designed and maintained Kubernetes deployment pipelines"},
              %{"text" => "Wrote the team's runbooks"}
            ]
          }
        ],
        "skills" => [
          %{"name" => "Kubernetes"},
          %{"name" => "Terraform"},
          %{"name" => "Go"},
          %{"name" => "Writing"}
        ]
      }

      {:ok, resume: resume}
    end

    test "coverage counts the tags the text actually names", %{resume: resume} do
      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["Kubernetes", "AWS"])

      assert result["matched_tags_count"] == 1
      assert result["coverage_score"] == 0.5
    end

    test "skills are kept by name, and only the ones the JD names", %{resume: resume} do
      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["kubernetes", "terraform"])

      assert Enum.map(result["skills"], & &1["name"]) == ["Kubernetes", "Terraform"]
    end

    test "the skills a reader sees are the matched ones and then the rest of the stack", %{
      resume: resume
    } do
      # Coverage counts `skills`. A document needs a stack: the operator sends
      # this file to a hiring manager, and "AWS, Kubernetes" out of a 26-skill
      # resume reads as a thin candidate rather than a filtered one.
      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["kubernetes", "terraform"])

      section = Enum.map(result["skills_section"], & &1["name"])

      assert Enum.take(section, 2) == ["Kubernetes", "Terraform"]
      assert length(section) > 2
      refute Enum.any?(Enum.drop(section, 2), &(&1 in ["Kubernetes", "Terraform"]))
    end

    test "a bullet that names the tag sorts above one that does not", %{resume: resume} do
      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["kubernetes"])

      [role] = result["roles"]
      [first, second] = role["bullets"]

      assert first["tag_score"] > second["tag_score"]
      assert first["selected_text"] =~ "Kubernetes"
    end

    test "a short tag is not matched inside a longer word" do
      resume = %{
        "identity" => %{"summary" => "x"},
        "roles" => [],
        "skills" => [%{"name" => "Google Cloud"}]
      }

      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["Go"])

      assert result["matched_tags_count"] == 0
      assert result["coverage_score"] == 0.0
    end
  end

  describe "calculate_tag_overlap/2" do
    test "counts intersection of tags" do
      tags1 = ["platform", "kubernetes", "python"]
      tags2 = ["kubernetes", "python", "go"]

      score = BotArmyJobApplications.ResumeComposer.calculate_tag_overlap(tags1, tags2)

      assert score == 2
    end

    test "returns 0 when no overlap" do
      tags1 = ["a", "b", "c"]
      tags2 = ["x", "y", "z"]

      score = BotArmyJobApplications.ResumeComposer.calculate_tag_overlap(tags1, tags2)

      assert score == 0
    end

    test "handles empty lists" do
      assert BotArmyJobApplications.ResumeComposer.calculate_tag_overlap([], []) == 0
      assert BotArmyJobApplications.ResumeComposer.calculate_tag_overlap(["a"], []) == 0
      assert BotArmyJobApplications.ResumeComposer.calculate_tag_overlap([], ["b"]) == 0
    end

    test "handles duplicate tags" do
      tags1 = ["platform", "platform", "kubernetes"]
      tags2 = ["platform", "kubernetes"]

      # Should use unique tags (sets)
      score = BotArmyJobApplications.ResumeComposer.calculate_tag_overlap(tags1, tags2)

      assert score == 2
    end
  end

  describe "edge cases" do
    test "handles resume with no roles" do
      resume = %{
        "identity" => %{"summary" => "Test"},
        "skills" => [%{"name" => "Skill1", "tags" => ["tag1"]}]
      }

      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["tag1"])

      assert is_map(result)
    end

    test "handles resume with no skills" do
      resume = %{
        "identity" => %{"summary" => "Test"},
        "roles" => [%{"title" => "Role1", "bullets" => []}]
      }

      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["tag1"])

      assert is_map(result)
    end

    test "handles bullet with no tags" do
      resume = %{
        "identity" => %{"summary" => "Test"},
        "roles" => [
          %{
            "title" => "Role1",
            "bullets" => [%{"text" => "Did something"}]
          }
        ]
      }

      result = BotArmyJobApplications.ResumeComposer.compose(resume, ["tag1"])

      assert is_map(result)
    end
  end
end

defmodule BotArmyJobApplications.ArtifactHandlerFormatTest do
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Handlers.ArtifactHandler

  @roles [
    %{
      "title" => "SRE",
      "company" => "Filevine",
      "bullets" => [%{"selected_text" => "Ran Kubernetes"}, %{"selected_text" => "Owned paging"}]
    }
  ]

  test "the variant carries the skills the composer picked, because the source resume does" do
    md =
      ArtifactHandler.format_resume_bullets(@roles, "Systems engineer", [
        %{"name" => "Kubernetes"},
        %{"name" => "Terraform"},
        %{"name" => ""},
        %{"name" => nil}
      ])

    assert md =~ "## Summary\nSystems engineer"
    assert md =~ "## Skills\nKubernetes, Terraform"
    assert md =~ "### SRE at Filevine"
    assert md =~ "- Ran Kubernetes"
  end

  test "a title that already names the company does not say it twice" do
    # The vault resume writes "Founder — Ergon Automation Labs", so an
    # unconditional " at company" produced "Founder — Ergon Automation Labs at
    # Ergon Automation Labs" in a document the operator sends to a hiring manager.
    roles = [
      %{
        "title" => "Founder — Ergon Automation Labs",
        "company" => "Ergon Automation Labs",
        "bullets" => []
      },
      %{"title" => "SRE", "company" => "Filevine", "bullets" => []}
    ]

    md = ArtifactHandler.format_resume_bullets(roles, "Systems engineer", [])

    assert md =~ "### Founder — Ergon Automation Labs\n"
    refute md =~ "Ergon Automation Labs at Ergon Automation Labs"
    assert md =~ "### SRE at Filevine"
  end

  test "education and the compressed earlier roles are printed, not dropped" do
    # A resume is judged on where you studied and how long you have done this, and
    # both arrive in the source as sections the parser used to ignore entirely.
    md =
      ArtifactHandler.format_resume_bullets(@roles, "Systems engineer", [], %{
        "contact" => %{"phone" => "303-726-3059", "email" => "august.malson@gmail.com"},
        "education" => [
          %{
            "credential" => "Bachelor of Science, Computer Science",
            "institution" => "East Carolina University",
            "location" => "Greenville, North Carolina",
            "details" => "Business Administration Minor"
          }
        ],
        "earlier_roles" => [
          %{"title" => "Developer", "company" => "Research Square"},
          %{"title" => "Web Designer", "company" => "EPA"}
        ]
      })

    assert md =~ "303-726-3059 | august.malson@gmail.com"
    assert md =~ "## Education"
    assert md =~ "Bachelor of Science, Computer Science *(Business Administration Minor)*"
    assert md =~ "East Carolina University, Greenville, North Carolina"
    assert md =~ "## Earlier Roles"
    assert md =~ "Developer – Research Square | Web Designer – EPA"
  end

  test "the earlier roles the body already details are not printed twice" do
    roles = [
      %{"title" => "SRE", "company" => "Filevine", "bullets" => []},
      %{
        "title" => "Founder - Ergon Automation Labs",
        "company" => "Ergon Automation Labs",
        "bullets" => []
      }
    ]

    md =
      ArtifactHandler.format_resume_bullets(roles, "Systems engineer", [], %{
        "earlier_roles" => [
          %{"title" => "Sr. Site Reliability Engineer II", "company" => "Filevine"},
          %{"title" => "Founder", "company" => "Ergon Automation Labs"},
          %{"title" => "Web Designer", "company" => "EPA"}
        ]
      })

    assert md =~ "## Earlier Roles"
    assert md =~ "Web Designer – EPA"
    assert length(String.split(md, "Filevine")) == 2
    assert length(String.split(md, "Ergon Automation Labs")) == 2
  end

  test "a resume with no education or earlier roles prints neither heading" do
    md = ArtifactHandler.format_resume_bullets(@roles, "Systems engineer", [], %{})

    refute md =~ "## Education"
    refute md =~ "## Earlier Roles"
  end

  test "no skills means no empty heading" do
    md = ArtifactHandler.format_resume_bullets(@roles, "Systems engineer", [])
    refute md =~ "## Skills"
    assert md =~ "### SRE at Filevine"
  end
end
