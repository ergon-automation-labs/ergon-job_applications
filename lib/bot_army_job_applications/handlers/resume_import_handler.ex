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
        %{"ok" => false, "error" => to_string(reason), "stage" => stage}

      {:error, reason} ->
        Logger.error("ResumeImportHandler failed: #{inspect(reason)}")
        %{"ok" => false, "error" => to_string(reason), "stage" => "unknown"}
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

  defp parse_resume(resume_text, nats_conn) do
    Logger.info("[ResumeImportHandler] parse_resume starting")

    system_prompt = """
    You are a resume parser. Extract the candidate's information and return ONLY valid JSON with this structure:
    {
      "identity": {"name": "string", "summary": "string"},
      "roles": [{"title": "string", "company": "string"}],
      "skills": [{"name": "string"}]
    }
    """

    request = %{
      "query" => resume_text,
      "system_prompt" => system_prompt
    }

    Logger.debug("[ResumeImportHandler] parse_resume: calling query_llm")

    case query_llm(request, nats_conn) do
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

  defp query_llm(request, nats_conn) do
    Logger.info("[ResumeImportHandler] query_llm starting")

    if nats_conn == nil do
      Logger.error("[ResumeImportHandler] query_llm: NATS connection not configured")
      {:error, "nats connection not configured"}
    else
      Logger.info("[ResumeImportHandler] query_llm: sending request to llm.request.chat")

      case Gnat.request(nats_conn, "llm.request.chat", Jason.encode!(request), timeout: 30_000) do
        {:ok, %{body: body}} ->
          Logger.info("[ResumeImportHandler] query_llm: got response")

          case Jason.decode(body) do
            {:ok, response} ->
              Logger.info("[ResumeImportHandler] query_llm: response decoded")
              {:ok, response}

            {:error, err} ->
              Logger.error("[ResumeImportHandler] query_llm: JSON decode error: #{inspect(err)}")
              {:error, "invalid json response"}
          end

        {:error, reason} ->
          Logger.error("[ResumeImportHandler] query_llm: request failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  catch
    :exit, err ->
      Logger.error("[ResumeImportHandler] query_llm: exit exception: #{inspect(err)}")
      {:error, "nats connection error"}
  end

  defp extract_json_from_response(response) when is_map(response) do
    data = response["data"] || response["response"] || response

    if is_map(data) do
      {:ok, data}
    else
      case Jason.decode(to_string(data)) do
        {:ok, parsed} -> {:ok, parsed}
        {:error, _} -> {:error, "could not extract json"}
      end
    end
  end

  defp extract_json_from_response(_), do: {:error, "invalid response format"}

  defp validate_structure(parsed) when is_map(parsed) do
    with true <- is_map(parsed["identity"]),
         true <- is_list(parsed["roles"]),
         true <- is_list(parsed["skills"]) do
      {:ok, parsed}
    else
      _ -> {:error, "missing required fields"}
    end
  end

  defp validate_structure(_), do: {:error, "invalid parsed structure"}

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
            Logger.info(
              "[ResumeImportHandler] #{para_path} already imported as #{existing["id"]}"
            )

            %{
              "ok" => true,
              "resume_id" => existing["id"],
              "para_path" => para_path,
              "skipped" => true
            }

          :missing ->
            with {:ok, text} <- read_para(para_path),
                 {:ok, parsed} <- parse_resume(text, nats_conn),
                 {:ok, resume} <- store_resume(parsed, tenant_id, user_id, para_path) do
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
                  "error" => to_string(reason),
                  "stage" => stage,
                  "para_path" => para_path
                }

              {:error, reason} ->
                Logger.error("[ResumeImportHandler] para import failed: #{inspect(reason)}")

                %{
                  "ok" => false,
                  "error" => to_string(reason),
                  "stage" => "vault",
                  "para_path" => para_path
                }
            end
        end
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
