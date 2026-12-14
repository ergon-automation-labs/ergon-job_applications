defmodule BotArmyJobApplications.Handlers.ResumeImportHandler do
  @moduledoc """
  Handles resume file imports from TUI with automatic text extraction and LLM parsing.

  NATS endpoint: job.resume.import

  Payload, from a file on this node:
    {
      "file_path": "/path/to/resume.pdf",
      "tenant_id": "uuid",
      "user_id": "uuid" (optional)
    }

  Payload, from the PARA vault:
    {
      "para_path": "projects/Job_Search/abby_malson_resume.md",
      "tenant_id": "uuid",
      "user_id": "uuid" (optional)
    }

  The vault form exists because the resumes the radar *scores against* live in
  PARA and PARA is not on this node's disk (`Scoring.ParaReader` reads it over
  `para.fs.read`). Without it the radar could rank a listing against a resume
  the application surface then showed as "no resumes yet", and artifact
  generation — which requires a `resume_id` — had nothing to point at.

  Returns:
    {
      "ok": true,
      "resume_id": "uuid",
      "identity": {...},
      "roles": [...],
      "skills": [...]
    }
  """

  require Logger

  alias BotArmyJobApplications.TextExtractor
  alias BotArmyJobApplications.ResumeStore

  # A request from the wire arrives in the fleet's envelope, with the fields one
  # level down. `para_path` was read off the top level, so the vault import was
  # unreachable for any caller that followed the contract: the request fell
  # through to the file branch and was answered "missing file_path". Measured
  # 2026-12-13 — the only import that ever worked was a hand-written bare body.
  #
  # Both shapes are accepted, and the envelope's tenant and user are carried down
  # because those columns are NOT NULL and a caller should not have to say it
  # twice. A payload that names its own wins.
  def handle_import(%{"payload" => %{} = payload} = envelope, nats_conn) do
    payload
    |> Map.put("tenant_id", payload["tenant_id"] || envelope["tenant_id"])
    |> Map.put("user_id", payload["user_id"] || envelope["user_id"])
    |> handle_import(nats_conn)
  end

  def handle_import(%{"para_path" => path} = payload, nats_conn)
      when is_binary(path) and path != "" do
    handle_para_import(payload, nats_conn)
  end

  def handle_import(payload, nats_conn) when is_map(payload) do
    Logger.info(
      "[ResumeImportHandler] handle_import called with payload keys: #{inspect(Map.keys(payload))}"
    )

    file_path = payload["file_path"]
    tenant_id = payload["tenant_id"]
    user_id = payload["user_id"]

    Logger.debug(
      "[ResumeImportHandler] file_path=#{inspect(file_path)}, tenant_id=#{inspect(tenant_id)}, user_id=#{inspect(user_id)}"
    )

    cond do
      not is_binary(file_path) or file_path == "" ->
        Logger.warning("[ResumeImportHandler] validation failed: missing file_path")
        %{"ok" => false, "error" => "missing file_path", "stage" => "validation"}

      not is_binary(tenant_id) or tenant_id == "" ->
        Logger.warning("[ResumeImportHandler] validation failed: missing tenant_id")
        %{"ok" => false, "error" => "missing tenant_id", "stage" => "validation"}

      true ->
        Logger.info("[ResumeImportHandler] validation passed, starting import")
        import_resume(file_path, tenant_id, user_id, nats_conn)
    end
  end

  def handle_import(payload) do
    Logger.warning(
      "[ResumeImportHandler] handle_import called with invalid payload: #{inspect(payload)}"
    )

    %{"ok" => false, "error" => "invalid_payload", "stage" => "validation"}
  end

  defp import_resume(file_path, tenant_id, user_id, nats_conn) do
    Logger.info("[ResumeImportHandler] starting import_resume for #{file_path}")

    with {:ok, resume_text} <- extract_text(file_path),
         {:ok, parsed_data} <- parse_resume(resume_text, nats_conn),
         {:ok, resume} <- store_resume(parsed_data, tenant_id, user_id) do
      Logger.info("[ResumeImportHandler] import successful, resume_id=#{resume["id"]}")

      %{
        "ok" => true,
        "resume_id" => resume["id"],
        "identity" => resume["identity"],
        "roles" => resume["roles"],
        "skills" => resume["skills"]
      }
    else
      {:error, reason, stage} ->
        Logger.error("ResumeImportHandler failed at #{stage}: #{inspect(reason)}")
        %{"ok" => false, "error" => reason_text(reason), "stage" => stage}

      {:error, reason} ->
        Logger.error("ResumeImportHandler failed: #{inspect(reason)}")
        %{"ok" => false, "error" => reason_text(reason), "stage" => "unknown"}
    end
  end

  defp extract_text(file_path) do
    Logger.info("[ResumeImportHandler] extract_text starting for #{file_path}")

    case TextExtractor.extract(file_path, file_path) do
      {:ok, text} ->
        Logger.info(
          "[ResumeImportHandler] extract_text succeeded, got #{String.length(text)} bytes"
        )

        if String.trim(text) == "" do
          Logger.warning("[ResumeImportHandler] extract_text: file is empty")
          {:error, "file is empty or unreadable", "extraction"}
        else
          {:ok, text}
        end

      {:error, reason} ->
        Logger.error("[ResumeImportHandler] extract_text failed: #{inspect(reason)}")
        {:error, reason, "extraction"}
    end
  rescue
    e ->
      Logger.error("[ResumeImportHandler] extract_text exception: #{inspect(e)}")
      {:error, "extraction failed: #{inspect(e)}", "extraction"}
  end

  defp parse_resume(resume_text, _nats_conn) do
    Logger.info("[ResumeImportHandler] parse_resume starting")

    # The prompt asks for the bullets because that is where a resume's substance
    # lives. Without them the store wrote one empty ResumeRole per job title, the
    # artifact composer had nothing to select from, and every tailored resume came
    # out as a list of headings — 375 characters of skeleton for a 6146-character
    # source. Nothing downstream was broken; the parser was never asked.
    system_prompt = """
    You are a resume parser. Extract the candidate's information and return ONLY valid JSON with this structure:
    {
      "identity": {
        "name": "string",
        "summary": "string",
        "contact": {"phone": "string", "email": "string", "linkedin": "string"},
        "education": [{
          "credential": "string",
          "institution": "string",
          "location": "string",
          "details": "string"
        }],
        "earlier_roles": [{"title": "string", "company": "string"}]
      },
      "roles": [{
        "title": "string",
        "company": "string",
        "start_date": "string|null",
        "end_date": "string|null",
        "bullets": ["string"]
      }],
      "skills": [{"name": "string"}]
    }


    Rules:
    - `bullets` holds every bullet point written under that role, one string per
      bullet, with the leading `-` removed. Copy them, do not summarise, do not
      merge two bullets into one, and do not invent a bullet that is not in the
      text. Keep any bold lead-in (e.g. `**Distributed Agent Runtime**: ...`).
    - `skills` are the technologies named in the resume, written the way the
      resume writes them: "Kubernetes", "Terraform", "AWS", "Python". Never a
      category ("Cloud", "Observability", "Scripting", "Version Control") — a
      category cannot be matched against a posting and it tells a reader nothing.
    - `contact` is the line under the candidate's name: phone, email, and
      LinkedIn or portfolio. Copy it exactly. Never invent one and never leave a
      placeholder where the text has a real value — a letter a hiring manager
      cannot answer is a letter that was not sent.
    - `education` is every credential the resume lists, in the order it lists
      them. `credential` is the qualification as written ("Bachelor of Science,
      Computer Science"), `institution` is the school, `location` is the city and
      state, `details` is any parenthetical (minor, honours, GPA). An empty
      `education` list is correct when the text has no education section.
    - `earlier_roles` is the roles the resume compresses into one line —
      "Developer – Research Square | Web Designer – EPA". One entry per role,
      title and company split out. These are real experience and the operator's
      years of it; an empty list is correct when there is no such line.
    - A role with no bullets gets `"bullets": []`.
    - `start_date` and `end_date` are ISO 8601 dates (`YYYY-MM-DD`). If the text
      gives only a year, use `YYYY-01-01`. If it gives a range, split it. If the
      role is current, `end_date` is null. Never put a range, `Present`, or prose
      in these two fields — a database column with a date type rejects the whole
      resume over one of them.
    """

    Logger.debug("[ResumeImportHandler] parse_resume: calling query_llm")

    case query_llm(system_prompt, resume_text) do
      {:ok, response} ->
        Logger.info("[ResumeImportHandler] parse_resume: got LLM response")

        case extract_json_from_response(response) do
          {:ok, parsed} ->
            Logger.info("[ResumeImportHandler] parse_resume: extracted JSON, validating")
            validate_structure(parsed)

          {:error, reason} ->
            Logger.error("[ResumeImportHandler] parse_resume: JSON extraction failed: #{reason}")
            {:error, reason, "parsing"}
        end

      {:error, reason} ->
        Logger.error("[ResumeImportHandler] parse_resume: LLM query failed: #{inspect(reason)}")
        {:error, reason, "parsing"}
    end
  rescue
    e ->
      Logger.error("[ResumeImportHandler] parse_resume exception: #{inspect(e)}")
      {:error, "parsing failed: #{inspect(e)}", "parsing"}
  end

  # `llm.request.chat` refuses `query`/`system_prompt` (`missing_prompt`) and
  # answers a flat map with `content`, `model_used`, `tokens` and no `ok` key.
  # Both halves of that were wrong here, so every import — file or vault — came
  # back "missing required fields" in ~110 ms and nothing was ever stored. Same
  # shape as `ParadigmTranslator.request_translation/1`, which already had it.
  @llm_timeout_ms 180_000

  # The asker is a module with `ask/1` so a test can answer without a broker — the
  # suite runs with no LLM (and no network) unless it opts in.
  defp llm_asker do
    Application.get_env(:bot_army_job_applications, :resume_llm_asker, __MODULE__)
  end

  @doc "Ask `llm.request.chat`. The default `:resume_llm_asker`; tests replace it."
  def ask(payload) do
    BotArmyLibraryRuntime.NATS.Publisher.request("llm.request.chat", payload,
      timeout_ms: @llm_timeout_ms
    )
  end

  defp query_llm(system_prompt, resume_text) do
    payload = %{
      "messages" => [
        %{"role" => "system", "content" => system_prompt},
        %{"role" => "user", "content" => resume_text}
      ],
      "source" => "local_ollama",
      "temperature" => 0,
      "think" => false
    }

    case llm_asker().ask(payload) do
      {:ok, reply} when is_map(reply) ->
        {:ok, reply}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Reduce an `llm.request.chat` reply to the map it asked for.

  The reply is flat: `%{"content" => "{\"identity\": ...}"}`. Older shapes put the
  body under `data`/`response`; all three are accepted here, and a fenced
  ```json block is unwrapped, because a model that answers in prose is not a
  reason to throw the parse away.
  """
  def extract_json_from_response(response) when is_map(response) do
    cond do
      # A refusal is not an answer. `%{"code" => "validation_error", "ok" => false}`
      # used to sail through as a "parsed" map and fail later as "missing
      # required fields", which named the wrong problem.
      Map.get(response, "ok") == false ->
        {:error, {:llm_refused, response["error"] || response["code"] || "refused"}}

      is_nil(Map.get(response, "content")) and is_binary(Map.get(response, "code")) ->
        {:error, {:llm_refused, response["error"] || response["code"]}}

      true ->
        response
        |> reply_body()
        |> decode_json_body()
    end
  end

  def extract_json_from_response(_), do: {:error, "invalid response format"}

  defp reply_body(reply) when is_map(reply) do
    case reply do
      %{"content" => content} when is_binary(content) ->
        content

      %{"data" => %{"content" => content}} when is_binary(content) ->
        content

      %{"data" => data} when is_map(data) ->
        data

      %{"response" => response} ->
        response

      other ->
        other
    end
  end

  defp decode_json_body(body) when is_map(body), do: {:ok, body}

  defp decode_json_body(body) when is_binary(body) do
    body
    |> strip_code_fence()
    |> Jason.decode()
    |> case do
      {:ok, parsed} when is_map(parsed) -> {:ok, parsed}
      {:ok, _} -> {:error, "response is not a json object"}
      {:error, _} -> {:error, "could not extract json"}
    end
  end

  defp decode_json_body(_), do: {:error, "could not extract json"}

  defp strip_code_fence(text) do
    case Regex.run(~r/```(?:json)?\s*(.+?)\s*```/s, text) do
      [_, inner] -> inner
      _ -> String.trim(text)
    end
  end

  # A model asked for a shape answers with the shape the *source* has. The vault
  # resume states its skills as a two-column table (`| Configuration Management |
  # SaltStack, Ansible |`), so a parse of it can answer `"skills": {"Configuration
  # Management": [...]}`; experience arrives as `experience` as often as `roles`,
  # and `education` / `contact` land at the top level as often as inside
  # `identity`. Requiring one topology refused the whole resume with "missing
  # required fields" and nothing logged about what arrived.
  defp validate_structure(parsed) when is_map(parsed) do
    roles = first_list(parsed, ~w(roles experience professional_experience work_experience))
    skills = first_list(parsed, ~w(skills core_skills technical_skills))

    identity =
      case parsed["identity"] do
        %{} = identity -> identity
        _ -> Map.take(parsed, ~w(name summary contact education earlier_roles))
      end

    identity =
      Enum.reduce(~w(contact education earlier_roles), identity, fn key, acc ->
        Map.put_new(acc, key, parsed[key])
      end)

    roles =
      case roles do
        list when is_list(list) ->
          list

        %{} = map ->
          map
          |> Enum.flat_map(fn
            {_group, list} when is_list(list) -> list
            {_group, other} -> [other]
          end)
          |> Enum.filter(&(is_map(&1) or is_binary(&1)))

        _ ->
          nil
      end

    with true <- is_map(identity),
         true <- is_list(roles),
         skills = normalize_skills(skills) do
      {:ok,
       normalize_roles(
         Map.merge(parsed, %{"identity" => identity, "roles" => roles, "skills" => skills})
       )}
    else
      _ ->
        Logger.warning(
          "[ResumeImportHandler] parse did not have the shape a resume needs: keys=#{inspect(Map.keys(parsed))}"
        )

        {:error, "missing required fields"}
    end
  end

  defp validate_structure(_), do: {:error, "invalid parsed structure"}

  defp first_list(map, keys) do
    Enum.find_value(keys, fn key ->
      case map[key] do
        nil -> nil
        value -> value
      end
    end)
  end

  # A model asked for `"bullets": ["string"]` sometimes answers
  # `[{"text": "..."}]` instead. Both mean the same thing to the store, and the
  # cost of being wrong here is every bullet silently dropped again.
  defp normalize_roles(parsed) do
    roles =
      Enum.map(parsed["roles"], fn
        role when is_map(role) ->
          role
          |> Map.put("bullets", normalize_bullets(role["bullets"]))
          |> Map.put("start_date", normalize_date(role["start_date"]))
          |> Map.put("end_date", normalize_date(role["end_date"]))

        other ->
          %{"title" => to_string(other), "company" => "", "bullets" => []}
      end)

    parsed
    |> Map.put("roles", roles)
    |> Map.put("identity", normalize_identity(parsed["identity"]))
    |> Map.put("skills", normalize_skills(parsed["skills"]))
  end

  # Everything in a resume that is not a role bullet: how to reach the candidate,
  # where they studied, and the compressed earlier-roles line. All of it was
  # dropped by a prompt that asked for a name and a summary, so the generated
  # variant and the cover letter could not mention any of it — the operator's own
  # contact details were missing from a letter he would send to a hiring manager.
  defp normalize_identity(identity) when is_map(identity) do
    identity
    |> Map.put("name", text(identity["name"]))
    |> Map.put("summary", text(identity["summary"]))
    |> Map.put("contact", normalize_contact(identity["contact"]))
    |> Map.put("education", normalize_education(identity["education"]))
    |> Map.put("earlier_roles", normalize_earlier_roles(identity["earlier_roles"]))
  end

  defp normalize_identity(_), do: %{"name" => "", "summary" => ""}

  defp normalize_contact(contact) when is_map(contact) do
    %{
      "phone" => text(contact["phone"]),
      "email" => text(contact["email"]),
      "linkedin" => text(contact["linkedin"] || contact["linked_in"] || contact["portfolio"])
    }
  end

  defp normalize_contact(_), do: %{"phone" => "", "email" => "", "linkedin" => ""}

  defp normalize_education(list) when is_list(list) do
    list
    |> Enum.map(fn
      %{} = entry ->
        %{
          "credential" => text(entry["credential"] || entry["degree"] || entry["qualification"]),
          "institution" => text(entry["institution"] || entry["school"] || entry["university"]),
          "location" => text(entry["location"]),
          "details" => text(entry["details"] || entry["minor"] || entry["honours"])
        }

      credential when is_binary(credential) ->
        %{
          "credential" => String.trim(credential),
          "institution" => "",
          "location" => "",
          "details" => ""
        }

      _ ->
        nil
    end)
    |> Enum.reject(fn entry ->
      is_nil(entry) or (entry["credential"] == "" and entry["institution"] == "")
    end)
  end

  defp normalize_education(_), do: []

  defp normalize_earlier_roles(list) when is_list(list) do
    list
    |> Enum.map(fn
      %{} = role ->
        %{"title" => text(role["title"]), "company" => text(role["company"])}

      line when is_binary(line) ->
        # "Developer – Research Square" is the shape the resume uses. The `u`
        # flag is load-bearing: without it the en dash is three bytes and the
        # character class matches none of them, so the whole line came back as a
        # title with no company.
        case Regex.split(~r/\s+[-–—]\s+/u, String.trim(line), parts: 2) do
          [title, company] -> %{"title" => title, "company" => company}
          [title] -> %{"title" => title, "company" => ""}
        end

      _ ->
        nil
    end)
    |> Enum.reject(fn role ->
      is_nil(role) or (role["title"] == "" and role["company"] == "")
    end)
  end

  defp normalize_earlier_roles(_), do: []

  # The source's skills section is a table, so a flat map means "category =>
  # technologies". Flatten it: a category cannot be matched against a posting, but
  # the technologies inside it can.
  defp normalize_skills(map) when is_map(map) do
    map
    |> Enum.flat_map(fn
      {_category, names} when is_list(names) -> names
      {_category, name} -> [name]
    end)
    |> normalize_skills()
  end

  defp normalize_skills(list) when is_list(list) do
    list
    |> Enum.map(fn
      %{} = skill -> Map.put(skill, "name", text(skill["name"]))
      name when is_binary(name) -> %{"name" => String.trim(name)}
      _ -> nil
    end)
    |> Enum.reject(&(is_nil(&1) or &1["name"] == ""))
  end

  defp normalize_skills(_), do: []

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_number(value), do: value |> to_string() |> String.trim()
  defp text(_), do: ""

  # The dates are what a model gets wrong first: asked for a start and an end it
  # answers "2019 – 2026" or "March 2025", and `resume_roles.start_date` is a
  # `:date`. The changeset then failed `{"is invalid"}` and the whole replace
  # rolled back — a resume with 45 skills and 30 bullets was refused over a
  # separator character. Take the year; say nothing rather than guess the month.
  defp normalize_date(%Date{} = date), do: Date.to_iso8601(date)

  defp normalize_date(value) when is_binary(value) do
    trimmed = String.trim(value)

    case Date.from_iso8601(trimmed) do
      {:ok, date} ->
        Date.to_iso8601(date)

      {:error, _} ->
        case Regex.run(~r/(\d{4})/, trimmed) do
          [_, year] -> "#{year}-01-01"
          _ -> nil
        end
    end
  end

  defp normalize_date(_), do: nil

  defp normalize_bullets(bullets) when is_list(bullets) do
    bullets
    |> Enum.map(fn
      text when is_binary(text) -> text
      %{"text" => text} when is_binary(text) -> text
      %{"bullet" => text} when is_binary(text) -> text
      _ -> nil
    end)
    |> Enum.reject(&(is_nil(&1) or String.trim(&1) == ""))
  end

  defp normalize_bullets(_), do: []

  @doc """
  Import a resume whose text is in the PARA vault.

  Same parse and same store as a file import; only the source of the bytes
  differs, because the vault is served over `para.fs.read` and never sits on
  this node's disk. Idempotent on `para_path`: a second call returns the resume
  that is already there instead of creating a duplicate the operator has to
  clean up.
  """
  def handle_para_import(payload, nats_conn) when is_map(payload) do
    para_path = payload["para_path"]
    tenant_id = payload["tenant_id"]
    user_id = payload["user_id"]

    cond do
      not is_binary(para_path) or para_path == "" ->
        %{"ok" => false, "error" => "missing para_path", "stage" => "validation"}

      not is_binary(tenant_id) or tenant_id == "" ->
        %{"ok" => false, "error" => "missing tenant_id", "stage" => "validation"}

      true ->
        case imported_resume(tenant_id, para_path) do
          {:ok, existing} ->
            # `force` exists because the stored resume is a parsed *derivative*:
            # a parser that dropped the bullets cannot be fixed by editing code
            # alone — every row it wrote needs re-reading from the vault. Same
            # path, same vault text, replace the derivative in place.
            if force?(payload) do
              reparse_into(tenant_id, para_path, existing)
            else
              Logger.info(
                "[ResumeImportHandler] #{para_path} already imported as #{existing["id"]}"
              )

              %{
                "ok" => true,
                "resume_id" => existing["id"],
                "para_path" => para_path,
                "skipped" => true
              }
            end

          :missing ->
            with {:ok, text} <- read_para(para_path),
                 {:ok, parsed} <- parse_resume(text, nats_conn),
                 {:ok, resume} <-
                   store_resume(parsed, tenant_id, operator_user_id(user_id), para_path) do
              %{
                "ok" => true,
                "resume_id" => resume["id"],
                "para_path" => para_path,
                "identity" => resume["identity"],
                "roles" => resume["roles"],
                "skills" => resume["skills"]
              }
            else
              {:error, reason, stage} ->
                Logger.error(
                  "[ResumeImportHandler] para import failed at #{stage}: #{inspect(reason)}"
                )

                %{
                  "ok" => false,
                  "error" => reason_text(reason),
                  "stage" => stage,
                  "para_path" => para_path
                }

              {:error, reason} ->
                Logger.error("[ResumeImportHandler] para import failed: #{inspect(reason)}")

                %{
                  "ok" => false,
                  "error" => reason_text(reason),
                  "stage" => "vault",
                  "para_path" => para_path
                }
            end
        end
    end
  end

  defp force?(payload), do: payload["force"] in [true, "true"]

  defp reparse_into(tenant_id, para_path, existing) do
    with {:ok, text} <- read_para(para_path),
         {:ok, parsed} <- parse_resume(text, nil) do
      payload = %{
        "identity" => parsed["identity"],
        "roles" => parsed["roles"],
        "skills" => parsed["skills"]
      }

      case resume_store().replace_full(tenant_id, existing["id"], payload) do
        {:ok, resume} ->
          Logger.info("[ResumeImportHandler] re-imported #{para_path} into #{existing["id"]}")

          %{
            "ok" => true,
            "resume_id" => resume["id"],
            "para_path" => para_path,
            "replaced" => true,
            "roles" => resume["roles"],
            "skills" => resume["skills"]
          }

        {:error, reason} ->
          Logger.error("[ResumeImportHandler] replace_full failed: #{inspect(reason)}")
          %{"ok" => false, "error" => reason_text(reason), "stage" => "storage"}
      end
    else
      {:error, reason, stage} ->
        %{"ok" => false, "error" => reason_text(reason), "stage" => stage}

      {:error, reason} ->
        %{"ok" => false, "error" => reason_text(reason), "stage" => "vault"}
    end
  end

  # Two seam points, both already used by the scorer: `:resume_reader` is the
  # `read/1` module that talks to the vault (`Scoring.ParaReader` in production,
  # a stub in tests) and `:resume_store` is the store the artifact handler also
  # resolves through config.
  defp para_reader do
    Application.get_env(
      :bot_army_job_applications,
      :resume_reader,
      BotArmyJobApplications.Scoring.ParaReader
    )
  end

  defp resume_store do
    Application.get_env(:bot_army_job_applications, :resume_store, ResumeStore)
  end

  # A vault refusal is `{:refused, "path is not a file"}`, not a string; calling
  # `to_string/1` on it raised inside the error path and turned a clean "the
  # vault said no" into a crash the operator had to read the log to understand.
  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  defp read_para(para_path) do
    case para_reader().read(para_path) do
      {:ok, text} when is_binary(text) ->
        if String.trim(text) == "" do
          {:error, "vault file is empty", "vault"}
        else
          {:ok, text}
        end

      {:error, reason} ->
        {:error, reason, "vault"}
    end
  end

  defp imported_resume(tenant_id, para_path) do
    case resume_store().list(tenant_id) do
      {:ok, resumes} when is_list(resumes) ->
        case Enum.find(resumes, &(&1["source_file_path"] == para_path)) do
          nil -> :missing
          resume -> {:ok, resume}
        end

      _ ->
        :missing
    end
  end

  # The fleet's single operator. `resumes.user_id` is NOT NULL, so an import with
  # no user id used to die inside the transaction with a constraint violation and
  # nothing to show for a 40 s model call.
  @default_user_id "00000000-0000-0000-0000-000000000002"

  defp operator_user_id(nil) do
    BotArmyLibraryRuntime.ConfigLoader.get("BOT_ARMY_USER_ID", @default_user_id)
  end

  defp operator_user_id(user_id) when is_binary(user_id), do: user_id

  defp store_resume(parsed_data, tenant_id, user_id) do
    store_resume(parsed_data, tenant_id, user_id, nil)
  end

  defp store_resume(parsed_data, tenant_id, user_id, source_file_path) do
    Logger.info("[ResumeImportHandler] store_resume: storing to database")

    payload = %{
      "tenant_id" => tenant_id,
      "user_id" => user_id,
      "identity" => parsed_data["identity"],
      "roles" => parsed_data["roles"],
      "skills" => parsed_data["skills"]
    }

    Logger.debug("[ResumeImportHandler] store_resume: calling create_from_parsed")

    metadata = %{"tenant_id" => tenant_id, "user_id" => user_id}

    metadata =
      case source_file_path do
        path when is_binary(path) and path != "" -> Map.put(metadata, "file_path", path)
        _ -> metadata
      end

    case resume_store().create_from_parsed(payload, metadata) do
      {:ok, resume} ->
        Logger.info("[ResumeImportHandler] store_resume: success, resume_id=#{resume["id"]}")
        {:ok, resume}

      {:error, reason} ->
        Logger.error("[ResumeImportHandler] store_resume: database error: #{inspect(reason)}")
        {:error, reason, "storage"}
    end
  rescue
    e ->
      Logger.error("[ResumeImportHandler] store_resume exception: #{inspect(e)}")
      {:error, "storage failed: #{inspect(e)}", "storage"}
  end
end
