defmodule BotArmyJobApplications.ParadigmTranslator do
  @moduledoc """
  Translates "Corporate Pain" into "Sovereign Patterns" and generates
  an Attack Plan for high-signal job matches.
  """

  require Logger

  # Measured, not guessed: the same prompt against mini's `local_ollama`
  # answered in 60.8 s (12:49 on 2026-12-11). The library default is 10 s, so
  # every translation "timed out" while the model was still writing the attack
  # plan. This call already runs inside a `Task.start`, so the budget costs
  # nothing but patience.
  @translation_timeout_ms 180_000

  @doc """
  Analyze a job listing and synthesize a strategic attack plan.
  """
  def translate(listing, tenant_id) when is_map(listing) do
    Logger.info("Translating listing #{listing["id"]} into Sovereign paradigm")

    prompt = build_translation_prompt(listing)

    # Request translation from the LLM
    case request_translation(prompt) do
      {:ok, translation} ->
        {:ok, translation}

      {:error, reason} ->
        Logger.error("Translation failed for #{listing["id"]}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp build_translation_prompt(listing) do
    role = listing["role_title"]
    company = listing["company"]
    jd = listing["jd_text"] || "No description provided."

    """
    You are a Sovereign Intelligence Strategist. Your task is to translate a corporate job description into a "Sovereign Attack Plan."

    Goal: Shift the perspective from "How do I fit their requirements?" to "How does my Sovereign system solve their structural pain?"

    Listing:
    Company: #{company}
    Role: #{role}
    JD: #{jd}

    Analysis Process:
    1. Identify Pain Markers: Find the specific architectural friction (e.g., "struggling with LLM reliability", "complex multi-agent orchestration", "bottlenecks in human-AI steering").
    2. Map to Sovereign Patterns: Map those pain points to specific Bot Army patterns (e.g., "Blackboard-based shared memory", "Driver-based HAL", "Sieve-based triage", "Operator-centric surfaces").
    3. Synthesize the "Paradigm Match": Define why this role is actually a la "Sovereign Architect" role in disguise.
    4. Create the Attack Plan:
       - The Hook: A provocative opening statement that identifies their pain better than they have.
       - The Solution: How the Sovereign system solves this pain.
       - The Decree: A strategic "decree" for the role (e.g., "Move from Prompt Engineering to Systemic Orchestration").

    Output Format (JSON):
    {
      "detected_pain": ["Pain Point 1", "Pain Point 2"],
      "mapped_patterns": ["Pattern A", "Pattern B"],
      "paradigm_match": "Strategic summary of why this is a Sovereign match",
      "attack_plan": {
        "hook": "The provocative hook",
        "solution": "The Sovereign solution",
        "decree": "The strategic decree"
      }
    }

    Output ONLY JSON.
    """
  end

  @doc """
  How long a translation may take, in milliseconds.

  Public so the number can be asserted against the provider it was measured on
  rather than re-derived by watching a log line say `:timeout`.
  """
  def request_timeout_ms, do: @translation_timeout_ms

  defp request_translation(prompt) do
    payload = %{
      "prompt_context" => %{"prompt" => prompt},
      "source" => "local_ollama",
      "temperature" => 0.3,
      "think" => false
    }

    case BotArmyLibraryRuntime.NATS.Publisher.request("llm.request.chat", payload,
           timeout_ms: @translation_timeout_ms
         ) do
      {:ok, %{"ok" => true} = reply} ->
        {:ok, parse_json_response(reply)}

      {:ok, %{"ok" => false, "error" => error}} ->
        {:error, error}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_json_response(reply) do
    content = content_of(reply)

    case Jason.decode(content) do
      {:ok, data} ->
        data

      {:error, _} ->
        # Fallback: try to extract JSON from markdown
        case Regex.run(~r/\{.*?\}/s, content) do
          [json | _] ->
            case Jason.decode(json) do
              {:ok, data} -> data
              _ -> %{"error" => "could not parse JSON response"}
            end

          _ ->
            %{"error" => "no JSON found in response"}
        end
    end
  end

  defp content_of(%{"data" => data}) when is_map(data), do: content_of(data)
  defp content_of(%{} = map), do: map["content"] || map["answer"] || map["text"]
  defp content_of(text) when is_binary(text), do: text
  defp content_of(_), do: nil
end
