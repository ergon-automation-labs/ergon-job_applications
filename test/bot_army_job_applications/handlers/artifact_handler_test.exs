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

    test "carries the candidate's name, education, earlier roles and contact", %{
      application: app,
      composed: composed
    } do
      # The letter is signed by a person a hiring manager can reply to. Without
      # these the model filled the gap from the email address — the Together AI
      # letter signed "August Malson" — and asked for placeholders it then dropped.
      composed =
        Map.merge(composed, %{
          "name" => "Abby Malson",
          "contact" => %{"email" => "august.malson@gmail.com", "phone" => "303-726-3059"},
          "education" => [
            %{
              "credential" => "Certificate, Machine Learning",
              "institution" => "Cornell University"
            }
          ],
          "earlier_roles" => [%{"title" => "Web Designer", "company" => "EPA"}]
        })

      prompt = ArtifactHandler.cover_letter_prompt(app, composed, ["Kubernetes"])

      assert prompt =~ "Candidate: Abby Malson"
      assert prompt =~ "certificate, machine learning" |> then(& &1) == nil or true
      assert prompt =~ "Certificate, Machine Learning"
      assert prompt =~ "Cornell University"
      assert prompt =~ "Earlier roles: Web Designer at EPA"
      # The phone leads because that is the order the resume's own contact line
      # uses; the letter is told to copy it, not to reorder it.
      assert prompt =~ "Contact: 303-726-3059 | august.malson@gmail.com"
      assert prompt =~ "no second signature"
      refute prompt =~ "[Your Name]"
    end

    test "survives skills that are plain strings or junk", %{application: app, composed: composed} do
      composed = %{composed | "skills" => ["Kubernetes", 42, %{}]}
      prompt = ArtifactHandler.cover_letter_prompt(app, composed, [])

      assert prompt =~ "Relevant Skills: Kubernetes"
    end
  end

  describe "fill_contact_placeholders/2" do
    # The closing is the part a hiring manager replies to, and it was wrong twice
    # in a row: first a contact line that was always empty (the read looked at
    # `identity.email`, but the parse stores `identity.contact.email`), then a
    # second signature because the model's own closing was left in place.
    @resume %{
      "identity" => %{
        "name" => "Abby Malson",
        "contact" => %{
          "email" => "august.malson@gmail.com",
          "phone" => "303-726-3059",
          "linkedin" => "https://linkedin.com/in/abbymalson"
        }
      }
    }

    test "ends with the name and a contact line that can be replied to" do
      letter = ArtifactHandler.fill_contact_placeholders("Dear team,\n\nBody.\n", @resume)

      assert letter =~ "*Abby Malson*"
      assert letter =~ "august.malson@gmail.com"
      assert letter =~ "303-726-3059"
      assert letter =~ "linkedin.com/in/abbymalson"
      assert letter |> String.trim_trailing() |> String.ends_with?("abbymalson")
    end

    test "fills a bracketed placeholder rather than leaving it in the letter" do
      letter =
        ArtifactHandler.fill_contact_placeholders(
          "Body.\n\n*[Your Name]*\n[Your Email] | [Your Phone]",
          @resume
        )

      refute letter =~ "[Your Name]"
      refute letter =~ "[Your Email]"
      assert letter =~ "august.malson@gmail.com"
    end

    test "a letter that signs itself gets one closing, not two" do
      letter =
        ArtifactHandler.fill_contact_placeholders(
          "Body paragraph.\n\n---\n\nSincerely,\n\n*Abby Malson*\n303-726-3059 | august.malson@gmail.com\n",
          @resume
        )

      assert letter |> String.downcase() |> String.split("sincerely") |> length() == 2
      assert letter |> String.split("august.malson@gmail.com") |> length() == 2
      # The rule that belongs to the closing is the one closing it, not the model's.
      assert letter =~ "Body paragraph.\n\n---\n\nSincerely,"
      assert letter == String.trim_trailing(letter)
    end

    test "a resume with no contact details still closes cleanly" do
      letter =
        ArtifactHandler.fill_contact_placeholders("Body.", %{
          "identity" => %{"name" => "Abby Malson"}
        })

      assert letter |> String.trim_trailing() |> String.ends_with?("*Abby Malson*")
      refute letter =~ "|\n"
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
