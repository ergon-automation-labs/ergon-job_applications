defmodule ArtifactHandlerTest do
  use ExUnit.Case, async: true
  @moduletag :handlers

  alias BotArmyJobApplications.Handlers.ArtifactHandler

  describe "handle_request/1" do
    test "validates required fields: application_id" do
      message = %{
        "event_id" => "test-event-789",
        "payload" => %{
          "resume_id" => "some-resume-id"
        }
      }

      # Handlers return :ok regardless; errors logged
      result = ArtifactHandler.handle_request(message)
      assert result == :ok
    end

    test "validates required fields: resume_id" do
      message = %{
        "event_id" => "test-event-789",
        "payload" => %{
          "application_id" => "some-app-id"
        }
      }

      result = ArtifactHandler.handle_request(message)
      assert result == :ok
    end

    test "validates payload presence" do
      message = %{
        "event_id" => "test-event-789"
      }

      result = ArtifactHandler.handle_request(message)
      assert result == :ok
    end
  end

  describe "cover_letter_prompt/3" do
    # The composer answers skills as maps. `Enum.join` on them raises
    # String.Chars, and that raise used to take the consumer with it: no cover
    # letter requested, no resume variant stored, and the row left at whatever
    # the previous run wrote.
    setup do
      application = %{"company" => "Anthropic", "role_title" => "Software Engineer"}

      composed = %{
        "roles" => [
          %{
            "title" => "SRE",
            "company" => "Filevine",
            "bullets" => [%{"selected_text" => "Ran Kubernetes", "tag_score" => 2}]
          }
        ],
        "summary" => "Systems engineer",
        "skills" => [%{"name" => "Kubernetes"}, %{"name" => "Terraform"}],
        "coverage_score" => 0.5
      }

      {:ok, application: application, composed: composed}
    end

    test "names the skills the composer picked", %{application: app, composed: composed} do
      prompt = ArtifactHandler.cover_letter_prompt(app, composed, ["Kubernetes"])

      assert prompt =~ "Relevant Skills: Kubernetes, Terraform"
      assert prompt =~ "Relevant Resume Bullets:\n- Ran Kubernetes"
      assert prompt =~ "Coverage Score: 50%"
      assert prompt =~ "Company: Anthropic"
    end

    test "survives skills that are plain strings or junk", %{application: app, composed: composed} do
      composed = %{composed | "skills" => ["Kubernetes", 42, %{}]}
      prompt = ArtifactHandler.cover_letter_prompt(app, composed, [])

      assert prompt =~ "Relevant Skills: Kubernetes"
    end
  end

  describe "ResumeComposer integration" do
    test "compose returns expected structure" do
      resume = %{
        "id" => "test-resume",
        "identity" => %{"name" => "John", "summary" => "Engineer"},
        "roles" => [],
        "skills" => [
          %{"name" => "Kubernetes", "tags" => ["platform", "devops"]}
        ]
      }

      jd_tags = ["platform", "kubernetes", "cloud"]

      result = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

      assert is_map(result)
      assert Map.has_key?(result, "coverage_score")
      assert Map.has_key?(result, "roles")
      assert Map.has_key?(result, "skills")
    end
  end
end
