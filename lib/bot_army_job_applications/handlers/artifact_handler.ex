defmodule BotArmyJobApplications.Handlers.ArtifactHandler do
  @moduledoc """
  Handles artifact generation for job applications.

  Two-phase LLM orchestration:
  1. JD analysis phase - Extract tags from JD text
  2. Compose phase - Select resume bullets and generate cover letter
  """

  require Logger

  defp resume_store do
    Application.get_env(
      :bot_army_job_applications,
      :resume_store,
      BotArmyJobApplications.ResumeStore
    )
  end

  @doc """
  Handle artifact request.

  Initiates the two-phase artifact generation pipeline.
  """
  def handle_request(message) do
    %{tenant_id: tenant_id, user_id: _user_id} =
      BotArmyLibraryCore.Tenant.extract_context(message)

    event_id = message["event_id"]
    payload = message["payload"]

    case validate_artifact_request(payload) do
      :ok ->
        application_id = payload["application_id"]
        resume_id = payload["resume_id"]

        case BotArmyJobApplications.ApplicationServer.get(application_id) do
          {:ok, application} ->
            case resume_store().get(tenant_id, resume_id) do
              {:ok, resume} ->
                # Start JD analysis phase
                initiate_jd_analysis(application, resume, event_id)

              {:error, :not_found} ->
                Logger.error("Resume not found: #{resume_id}")

                BotArmyJobApplications.NATS.Publisher.publish_error(
                  event_id,
                  :not_found,
                  "Resume not found"
                )
            end

          {:error, :not_found} ->
            Logger.error("Application not found: #{application_id}")

            BotArmyJobApplications.NATS.Publisher.publish_error(
              event_id,
              :not_found,
              "Application not found"
            )
        end

      {:error, reason} ->
        Logger.warning("Invalid artifact request: #{inspect(reason)}")

        BotArmyJobApplications.NATS.Publisher.publish_error(
          event_id,
          reason,
          "Invalid artifact request"
        )
    end
  end

  @doc """
  Handle JD analysis response.

  Receives LLM-generated response with JD tags and initiates resume composition.
  """
  def handle_jd_analysis_response(message) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(message)
    source_metadata = message["source_metadata"] || %{}
    application_id = source_metadata["application_id"]
    resume_id = source_metadata["resume_id"]
    payload = message["payload"]

    # Extract JSON from LLM response completion
    case extract_json_field(payload["completion"], "tags") do
      {:ok, jd_tags} ->
        if resume_id do
          # Try ApplicationServer first (fast, in-memory), fall back to database
          application =
            case BotArmyJobApplications.ApplicationServer.get(application_id) do
              {:ok, app} ->
                {:ok, app}

              {:error, :not_found} ->
                # Application process not in registry (e.g., after restart)
                # Try loading from database directly
                case BotArmyJobApplications.Repo.get(
                       BotArmyJobApplications.Schemas.Application,
                       application_id
                     ) do
                  nil -> {:error, :not_found}
                  db_app -> {:ok, schema_to_map(db_app)}
                end
            end

          case application do
            {:ok, application_data} ->
              case resume_store().get(tenant_id, resume_id) do
                {:ok, resume} ->
                  # Compose resume for this JD
                  composed = BotArmyJobApplications.ResumeComposer.compose(resume, jd_tags)

                  # Update application with JD tags and coverage score
                  BotArmyJobApplications.ApplicationServer.set_artifacts(
                    application_id,
                    %{
                      "jd_tags" => jd_tags,
                      "coverage_score" => composed["coverage_score"]
                    }
                  )

                  # Initiate cover letter generation
                  initiate_cover_letter_generation(
                    application_data,
                    composed,
                    jd_tags,
                    application_id,
                    resume_id
                  )

                {:error, :not_found} ->
                  Logger.error("Resume not found during JD analysis")
              end

            {:error, :not_found} ->
              Logger.error("Application not found during JD analysis: #{application_id}")
          end
        else
          Logger.error("No resume_id in source_metadata during JD analysis: #{application_id}")
        end

      {:error, reason} ->
        Logger.error("Failed to extract JD tags from LLM response: #{inspect(reason)}")
    end
  end

  @doc """
  Handle cover letter response.

  Receives LLM-generated cover letter text and completes artifact generation.
  """
  def handle_cover_letter_response(message) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(message)
    source_metadata = message["source_metadata"] || %{}
    application_id = source_metadata["application_id"]
    resume_id = source_metadata["resume_id"]
    payload = message["payload"]

    # LLM returns the cover letter text in completion field
    cover_letter_md = payload["completion"] || ""

    case BotArmyJobApplications.ApplicationServer.get(application_id) do
      {:ok, application} ->
        # Get the composed resume from artifacts
        artifacts = application["artifacts"] || %{}

        # Post-process cover letter to fill in contact info from resume
        processed_cover_letter =
          if resume_id do
            case resume_store().get(tenant_id, resume_id) do
              {:ok, resume} ->
                fill_contact_placeholders(cover_letter_md, resume)

              {:error, _} ->
                cover_letter_md
            end
          else
            cover_letter_md
          end

        # Update artifacts with cover letter
        final_artifacts =
          Map.merge(artifacts, %{
            "cover_letter_md" => processed_cover_letter,
            "composed_at" =>
              NaiveDateTime.utc_now()
              |> NaiveDateTime.truncate(:second)
              |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
          })

        case BotArmyJobApplications.ApplicationServer.set_artifacts(
               application_id,
               final_artifacts
             ) do
          {:ok, updated_app} ->
            Logger.info("Artifacts complete for application: #{application_id}")

            # Publish cover letter result (arrives after LLM)
            publish_cover_letter_result(updated_app, cover_letter_md)

            # Also publish combined artifact result for backwards compatibility
            publish_artifact_result(updated_app)

          {:error, reason} ->
            Logger.error("Failed to set final artifacts: #{inspect(reason)}")
        end

      {:error, :not_found} ->
        Logger.error("Application not found during cover letter response: #{application_id}")
    end
  end

  @doc """
  Handle artifact update from TUI.

  Allows user to edit generated artifacts (resume variant or cover letter) via the TUI.
  """
  def handle_update(message) do
    payload = message["payload"]
    application_id = payload["application_id"]

    case BotArmyJobApplications.ApplicationServer.get(application_id) do
      {:ok, application} ->
        artifacts = application["artifacts"] || %{}

        # Update resume_md if provided
        artifacts =
          if Map.has_key?(payload, "resume_md") do
            Map.put(artifacts, "resume_md", payload["resume_md"])
          else
            artifacts
          end

        # Update cover_letter_md if provided
        artifacts =
          if Map.has_key?(payload, "cover_letter_md") do
            Map.put(artifacts, "cover_letter_md", payload["cover_letter_md"])
          else
            artifacts
          end

        # Add update timestamp
        artifacts =
          Map.put(
            artifacts,
            "updated_at",
            NaiveDateTime.utc_now()
            |> NaiveDateTime.truncate(:second)
            |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
          )

        case BotArmyJobApplications.ApplicationServer.set_artifacts(application_id, artifacts) do
          {:ok, _updated_app} ->
            Logger.info("Artifacts updated for application: #{application_id}")

          {:error, reason} ->
            Logger.error("Failed to update artifacts: #{inspect(reason)}")
        end

      {:error, :not_found} ->
        Logger.error("Application not found for artifact update: #{application_id}")
    end
  end

  # Private helpers

  defp validate_artifact_request(payload) when is_map(payload) do
    with :ok <- require_field(payload, "application_id"),
         :ok <- require_field(payload, "resume_id") do
      :ok
    else
      err -> err
    end
  end

  defp validate_artifact_request(_), do: {:error, :invalid_payload}

  defp require_field(payload, field) do
    case payload do
      %{^field => value} when value not in [nil, ""] -> :ok
      _ -> {:error, {:missing_field, field}}
    end
  end

  defp initiate_jd_analysis(application, resume, event_id) do
    jd_text = application["jd_text"] || ""
    resume_id = resume["id"]

    # Build JD analysis prompt for LLM
    prompt = """
    Extract the most important skills, technologies, and qualifications from this job description.
    Return the result as JSON with a "tags" array of strings.

    Job Description:
    #{jd_text}

    Return only valid JSON in this format:
    {"tags": ["tag1", "tag2", "tag3", ...]}
    """

    llm_payload = %{
      "text" => prompt,
      "prompt_id" => "jd_analysis_#{application["id"]}"
    }

    case BotArmyJobApplications.NATS.Publisher.publish_llm_request_with_metadata(
           llm_payload,
           "jd_analysis",
           application["id"],
           %{"resume_id" => resume_id}
         ) do
      :ok ->
        Logger.info("Initiated JD analysis for application: #{application["id"]}")
        # Update application with pending signal
        BotArmyJobApplications.ApplicationServer.set_pending_signal(
          application["id"],
          %{"waiting_for" => "jd_analysis"}
        )

      {:error, reason} ->
        Logger.error("Failed to publish JD analysis request: #{inspect(reason)}")

        BotArmyJobApplications.NATS.Publisher.publish_error(
          event_id,
          reason,
          "Failed to initiate JD analysis"
        )
    end
  end

  defp initiate_cover_letter_generation(application, composed, jd_tags, application_id, resume_id) do
    prompt = cover_letter_prompt(application, composed, jd_tags)

    llm_payload = %{
      "text" => prompt,
      "prompt_id" => "cover_letter_#{application_id}"
    }

    case BotArmyJobApplications.NATS.Publisher.publish_llm_request_with_metadata(
           llm_payload,
           "cover_letter",
           application_id,
           %{"resume_id" => resume_id}
         ) do
      :ok ->
        Logger.info("Initiated cover letter generation for application: #{application_id}")
        # Store the composed resume for later use
        resume_md =
          format_resume_bullets(
            composed["roles"],
            composed["summary"],
            composed["skills_section"] || composed["skills"],
            %{
              "contact" => composed["contact"],
              "education" => composed["education"],
              "earlier_roles" => composed["earlier_roles"]
            }
          )

        BotArmyJobApplications.ApplicationServer.set_artifacts(
          application_id,
          %{
            "resume_md" => resume_md
          }
        )

        # Publish resume variant immediately (no LLM wait)
        publish_resume_variant_result(application, resume_md, composed["coverage_score"])

      {:error, reason} ->
        Logger.error("Failed to publish cover letter request: #{inspect(reason)}")
    end
  end

  @doc false
  # Public so the shape can be tested without an LLM round trip. The composer's
  # skills are maps; this used to `Enum.join` them directly, which raises
  # String.Chars once the composer starts returning any skills at all — and the
  # raise escapes into the consumer, so the cover letter is never requested and
  # the resume variant is never stored.
  def cover_letter_prompt(application, composed, jd_tags) do
    selected_bullets =
      composed["roles"]
      |> Enum.flat_map(fn role -> role["bullets"] end)
      |> Enum.sort_by(fn bullet -> bullet["tag_score"] end, :desc)
      |> Enum.take(10)

    selected_skills = composed["skills"] |> Enum.take(5)

    bullets_text =
      selected_bullets
      |> Enum.map(fn b -> "- #{b["selected_text"]}" end)
      |> Enum.join("\n")

    skills_text = Enum.map_join(selected_skills, ", ", &skill_name/1)

    """
    Write a professional cover letter for the following position. \
    Use the provided resume excerpts and tailor the letter to the job description keywords.

    Candidate: #{composed["name"]}
    Company: #{application["company"]}
    Position: #{application["role_title"]}
    Coverage Score: #{coverage_pct(composed["coverage_score"])}%

    Key Job Requirements (tags): #{Enum.join(jd_tags, ", ")}

    Relevant Resume Bullets:
    #{bullets_text}

    Relevant Skills: #{skills_text}

    Resume Summary: #{composed["summary"]}
    #{education_block(composed["education"])}#{earlier_roles_block(earlier_only(composed["earlier_roles"], composed["roles"]))}#{contact_block(composed["contact"])}
    Write a compelling cover letter in markdown format. Return only the markdown content, no code blocks.

    Use the education and earlier-roles experience above where it strengthens the
    letter; do not pad the letter restating it.

    End the letter exactly once, in this shape, filled from the fields above:

    ---

    Sincerely,

    *<the candidate's name, exactly as written above>*
    <the Contact line above, exactly as written>

    No bracketed placeholders, and no second signature: a letter that signs itself
    twice, or signs under a name taken from an email address, is a letter nobody
    sent.
    """
  end

  defp education_block([]), do: ""

  defp education_block(education) when is_list(education) do
    lines =
      Enum.map(education, fn entry ->
        details =
          case strip_parens(entry["details"]) do
            "" -> ""
            text -> " (#{text})"
          end

        [
          (entry["credential"] || "") <> details,
          [entry["institution"], entry["location"]]
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join(", ")
        ]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join(" — ")
      end)
      |> Enum.reject(&(&1 == ""))

    if lines == [], do: "", else: "Education: " <> Enum.join(lines, "; ") <> "\n"
  end

  defp education_block(_), do: ""

  defp earlier_roles_block([]), do: ""

  defp earlier_roles_block(roles) when is_list(roles) do
    line =
      roles
      |> Enum.map(fn role ->
        case role["company"] do
          company when company in [nil, ""] -> role["title"] || ""
          company -> "#{role["title"]} at #{company}"
        end
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("; ")

    if line == "", do: "", else: "Earlier roles: " <> line <> "\n"
  end

  defp earlier_roles_block(_), do: ""

  defp contact_block(contact) when is_map(contact) do
    line =
      [contact["phone"], contact["email"], contact["linkedin"]]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" | ")

    if line == "", do: "", else: "Contact: " <> line <> "\n"
  end

  defp contact_block(_), do: ""

  defp skill_name(%{"name" => name}) when is_binary(name), do: name
  defp skill_name(name) when is_binary(name), do: name
  defp skill_name(_), do: ""

  @doc false
  # Public so the shape can be tested without an LLM round trip. The composer
  # scores and filters the resume's skills for the job, and this function used to
  # drop them on the floor: the variant was a summary and a list of roles, while
  # the vault resume it was derived from leads with its skills.
  def format_resume_bullets(roles, summary, skills \\ [], extras \\ %{}) do
    header = """
    # Resume
    #{format_contact(extras["contact"])}

    ## Summary
    #{summary}

    #{format_skills(skills)}
    """

    roles_md =
      roles
      |> Enum.map(fn role ->
        bullets =
          role["bullets"]
          |> Enum.map(fn bullet -> "- #{bullet["selected_text"]}" end)
          |> Enum.join("\n")

        """
        ### #{role_heading(role)}
        #{bullets}
        """
      end)
      |> Enum.join("\n\n")

    header <>
      roles_md <>
      format_education(extras["education"]) <>
      format_earlier_roles(earlier_only(extras["earlier_roles"], roles))
  end

  # A resume with no way to answer it is not a resume. The parse used to keep a
  # name and a summary and drop the contact line that sits under the name, so the
  # variant — and the cover letter built from it — arrived nameless of address.
  defp format_contact(contact) when is_map(contact) do
    line =
      [contact["phone"], contact["email"], contact["linkedin"]]
      |> Enum.reject(&(is_nil(&1) or &1 == ""))
      |> Enum.join(" | ")

    if line == "", do: "", else: "\n" <> line
  end

  defp format_contact(_), do: ""

  # The model writes "details" with the parentheses the resume used — "(Business
  # Administration Minor)" — and the line below adds its own.
  defp strip_parens(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.trim_leading("(")
    |> String.trim_trailing(")")
    |> String.trim()
  end

  defp strip_parens(_), do: ""

  defp format_education([]), do: ""

  defp format_education(education) when is_list(education) do
    lines =
      Enum.map(education, fn entry ->
        credential = entry["credential"] || ""

        details =
          case strip_parens(entry["details"]) do
            "" -> ""
            text -> " *(#{text})*"
          end

        institution =
          [entry["institution"], entry["location"]]
          |> Enum.reject(&(is_nil(&1) or &1 == ""))
          |> Enum.join(", ")

        institution_line = if institution == "", do: nil, else: institution

        [credential <> details, institution_line]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n")
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    if lines == "", do: "", else: "\n## Education\n" <> lines <> "\n"
  end

  defp format_education(_), do: ""

  # The roles a resume compresses into one line are still experience, and they are
  # where "25+ years" is actually earned. They were dropped by a parser that only
  # asked for the roles with bullets.
  # The parser can put every role on the earlier-roles line, including the ones
  # the resume body already details. Printing both says Filevine twice.
  defp earlier_only(earlier_roles, main_roles) when is_list(earlier_roles) do
    described =
      main_roles
      |> Enum.map(&normalize_name(&1["company"] || &1["title"]))
      |> Enum.reject(&(&1 == ""))
      |> MapSet.new()

    Enum.reject(earlier_roles, fn role ->
      MapSet.member?(described, normalize_name(role["company"])) or
        MapSet.member?(described, normalize_name(role["title"]))
    end)
  end

  defp earlier_only(_earlier_roles, _main_roles), do: []

  defp normalize_name(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, " ")
    |> String.trim()
  end

  defp normalize_name(_), do: ""

  defp format_earlier_roles([]), do: ""

  defp format_earlier_roles(roles) when is_list(roles) do
    line =
      roles
      |> Enum.map(fn role ->
        case role["company"] do
          company when company in [nil, ""] -> role["title"] || ""
          company -> "#{role["title"]} – #{company}"
        end
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" | ")

    if line == "", do: "", else: "\n## Earlier Roles\n" <> line <> "\n"
  end

  defp format_earlier_roles(_), do: ""

  # "Founder — Ergon Automation Labs at Ergon Automation Labs" is what the
  # unconditional " at company" produced from a resume whose titles already name
  # the company. Say the company once.
  defp role_heading(role) do
    title = to_string(role["title"] || "")
    company = to_string(role["company"] || "")

    cond do
      company == "" -> title
      String.contains?(String.downcase(title), String.downcase(company)) -> title
      true -> "#{title} at #{company}"
    end
  end

  defp format_skills(skills) when is_list(skills) do
    case Enum.map(skills, & &1["name"]) |> Enum.reject(&(is_nil(&1) or &1 == "")) do
      [] -> ""
      names -> "## Skills\n#{Enum.join(names, ", ")}\n\n"
    end
  end

  defp format_skills(_), do: ""

  defp publish_artifact_result(application) do
    artifacts = application["artifacts"] || %{}
    coverage = application["coverage_score"] || artifacts["coverage_score"]

    event = %{
      "event" => "job.application.artifact.result",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => get_node_name(),
      "triggered_by" => "job_applications.bot",
      "schema_version" => "1.0",
      "payload" => %{
        "application_id" => application["id"],
        "company" => application["company"],
        "role_title" => application["role_title"],
        "cover_letter_md" => artifacts["cover_letter_md"],
        "resume_md" => artifacts["resume_md"],
        "coverage_score" => coverage
      }
    }

    BotArmyJobApplications.NATS.Publisher.publish(event)
  end

  defp publish_resume_variant_result(application, resume_md, coverage_score) do
    event = %{
      "event" => "job.application.resume_variant.result",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => get_node_name(),
      "triggered_by" => "job_applications.bot",
      "schema_version" => "1.0",
      "payload" => %{
        "application_id" => application["id"],
        "company" => application["company"],
        "role_title" => application["role_title"],
        "resume_md" => resume_md,
        "coverage_score" => coverage_score
      }
    }

    BotArmyJobApplications.NATS.Publisher.publish(event)
  end

  defp publish_cover_letter_result(application, cover_letter_md) do
    event = %{
      "event" => "job.application.cover_letter.result",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => get_node_name(),
      "triggered_by" => "job_applications.bot",
      "schema_version" => "1.0",
      "payload" => %{
        "application_id" => application["id"],
        "company" => application["company"],
        "role_title" => application["role_title"],
        "cover_letter_md" => cover_letter_md
      }
    }

    BotArmyJobApplications.NATS.Publisher.publish(event)
  end

  defp coverage_pct(n) when is_number(n) and n >= 0 and n <= 1, do: round(n * 100)
  defp coverage_pct(_), do: 0

  defp get_node_name do
    node() |> Atom.to_string()
  end

  defp extract_json_field(text, field_name) when is_binary(text) do
    # Try to extract JSON from text (may be wrapped in code fences)
    text_clean = String.trim(text)

    # Remove markdown code fences if present
    json_text =
      case text_clean do
        # Remove trailing ```
        "```json\n" <> rest -> String.slice(rest, 0..-5//-1)
        "```" <> rest -> String.slice(rest, 0..-5//-1)
        _ -> text_clean
      end

    case Jason.decode(json_text) do
      {:ok, data} when is_map(data) ->
        case Map.get(data, field_name) do
          value when is_list(value) -> {:ok, value}
          value when is_binary(value) -> {:ok, [value]}
          _ -> {:error, :field_not_found}
        end

      {:error, _} ->
        {:error, :invalid_json}
    end
  end

  defp extract_json_field(_, _) do
    {:error, :invalid_input}
  end

  defp schema_to_map(%BotArmyJobApplications.Schemas.Application{} = app) do
    %{
      "id" => app.id |> to_string(),
      "listing_id" => app.listing_id,
      "company" => app.company,
      "role_title" => app.role_title,
      "jd_url" => app.jd_url,
      "jd_text" => app.jd_text,
      "jd_tags" => app.jd_tags,
      "coverage_score" => app.coverage_score,
      "salary_range" => app.salary_range,
      "strategy" => app.strategy,
      "state" => app.state,
      "history" => app.history,
      "pending_signal" => app.pending_signal,
      "next_action" => app.next_action,
      "artifacts" => app.artifacts,
      "created_at" => app.inserted_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601(),
      "updated_at" => app.updated_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
    }
  end

  @doc """
  Fills the contact placeholders a model writes and puts exactly one closing on
  the letter: a rule, "Sincerely,", the candidate's name, the contact line.

  Public because the closing is the part a hiring manager uses to reply, and it
  was wrong twice — an empty contact line, then a second signature — without a
  test noticing.
  """
  def fill_contact_placeholders(cover_letter, resume)
      when is_binary(cover_letter) and is_map(resume) do
    identity = resume["identity"] || %{}
    contact = identity["contact"] || %{}

    # The parse stores the contact line under `identity.contact`; this read the
    # top level, so every placeholder was "unfilled" and `contact_line` was always
    # the empty string — the closing it appended had a name and nothing to reply to.
    name = text_or(identity["name"], "[Your Name]")
    email = text_or(contact["email"] || identity["email"], "[Your Email]")
    phone = text_or(contact["phone"] || identity["phone"], "[Your Phone]")
    linkedin = text_or(contact["linkedin"] || identity["linkedin"], "[Your LinkedIn / Portfolio]")

    # Build contact signature line (only include fields that have actual values)
    contact_line =
      Enum.reject(
        [
          if(email != "[Your Email]", do: email),
          if(phone != "[Your Phone]", do: phone),
          if(linkedin != "[Your LinkedIn / Portfolio]", do: linkedin)
        ],
        &is_nil/1
      )
      |> Enum.join(" | ")

    letter =
      cover_letter
      |> String.replace("[Your Name]", name)
      |> String.replace("*[Your Name]*", "*#{name}*")
      |> String.replace("[your name]", name)
      |> String.replace("[Your Email]", email)
      |> String.replace("[Your Phone]", phone)
      |> String.replace("[Your LinkedIn / Portfolio]", linkedin)
      |> String.replace("[Your LinkedIn / Portfolio URL]", linkedin)
      |> String.replace("[Your Email] | [Your Phone] | [Your LinkedIn / Portfolio]", contact_line)

    # Standardize signature format
    standardize_signature(letter, name, contact_line)
  end

  def fill_contact_placeholders(cover_letter, _resume) do
    cover_letter
  end

  # The `i` flag is the whole match: the model writes "Sincerely," with a capital
  # and the pattern without the flag silently found nothing, so the closing it
  # wrote was kept and a second one was appended.
  @sign_off ~r/^[ \t]*(?:sincerely|best regards|warm regards|kind regards|regards|thanks|thank you|respectfully)[,.!]?[ \t]*$/i

  # The model writes its own closing — a rule, "Sincerely,", its name, sometimes a
  # contact line — and then this appended a second one, so the letter signed
  # itself twice in the last four lines. Cut the model's closing off rather than
  # hoping it stops writing one.
  defp standardize_signature(cover_letter, name, contact_line) do
    body =
      cover_letter
      |> String.trim()
      |> drop_trailing_signature(name)

    closing = "\n\n---\n\nSincerely,\n\n*#{name}*"

    closing = if contact_line == "", do: closing, else: closing <> "\n" <> contact_line
    body <> closing
  end

  defp drop_trailing_signature(letter, name) do
    lines = String.split(letter, "\n")

    cut =
      lines
      |> Enum.with_index()
      |> Enum.reduce(nil, fn {line, index}, acc ->
        if Regex.match?(@sign_off, line), do: index, else: acc
      end)

    kept =
      case cut do
        nil -> lines
        index -> Enum.take(lines, index)
      end

    kept
    |> drop_trailing_junk(name)
    |> Enum.join("\n")
    |> String.trim_trailing()
  end

  # A blank line, a horizontal rule, the candidate's own name, or the contact
  # line — at the very end, one after another.
  defp drop_trailing_junk([], _name), do: []

  defp drop_trailing_junk(lines, name) do
    case Enum.reverse(lines) do
      [last | rest] ->
        if junk_tail?(last, name) do
          drop_trailing_junk(Enum.reverse(rest), name)
        else
          lines
        end

      [] ->
        []
    end
  end

  defp junk_tail?(line, name) do
    trimmed = String.trim(line)

    trimmed == "" or
      Regex.match?(~r/^[-_*]{3,}$/, trimmed) or
      Regex.match?(@sign_off, trimmed) or
      normalize_name(trimmed) == normalize_name(name) or
      (String.length(trimmed) < 160 and
         Regex.match?(~r/@|\+?\d[\d\s().-]{6,}|linkedin\.com/i, trimmed))
  end

  defp text_or(value, fallback) do
    case value do
      value when is_binary(value) ->
        if String.trim(value) == "", do: fallback, else: String.trim(value)

      _ ->
        fallback
    end
  end
end
