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
  def translate(listing) when is_map(listing) do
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

  @fit_attempts 2

  @doc """
  The fit voice: the posting read against the resume, in plain terms.

  Same JSON shape as `translate/1`, so the page draws both the same way. The
  profile is the one `Scoring.profile/0` loads from PARA, and the prompt is held to
  the resume and the posting: no invented numbers, and the fleet is described as
  one person's, not as a team's.
  """
  def translate_fit(listing, profile) when is_map(listing) do
    Logger.info("Fit translation for listing #{listing["id"]}")

    fit_with_retries(build_fit_prompt(listing, profile), listing["id"], @fit_attempts)
  end

  defp fit_with_retries(prompt, listing_id, attempts_left) do
    case prompt |> request_translation() |> check_fit() do
      {:ok, translation} ->
        {:ok, translation}

      {:error, reason} when attempts_left > 1 ->
        Logger.info("Fit translation retry for #{listing_id}: #{inspect(reason)}")
        fit_with_retries(prompt, listing_id, attempts_left - 1)

      {:error, reason} ->
        Logger.error("Fit translation failed for #{listing_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp check_fit({:ok, translation}) do
    case fit_problems(translation) do
      [] -> {:ok, translation}
      problems -> {:error, {:fit_rejected, problems}}
    end
  end

  defp check_fit({:error, _} = error), do: error

  # Phrases that claim team membership, first-person work, or scale the resume does not
  # state. Matched case-insensitively against the candidate-facing fields only.
  @overclaims [
    "uniquely",
    "our team",
    "we have",
    "i've ",
    "i have ",
    "i built",
    "i am ",
    "i'm ",
    "globally",
    "large-scale",
    "large scale",
    "production-grade",
    "enterprise",
    "massive",
    "proven",
    "proves",
    "expertise",
    "possesses",
    "achieving",
    "required reliability",
    "guarantee"
  ]

  @doc false
  def fit_problems(translation) when is_map(translation) do
    attack = translation["attack_plan"]

    incomplete =
      if is_map(attack) and
           Enum.all?(["hook", "solution", "decree"], &nonblank?(attack[&1])),
         do: [],
         else: [:attack_plan_incomplete]

    claims =
      translation
      |> Map.take(["paradigm_match", "attack_plan"])
      |> Map.values()
      |> Enum.flat_map(&strings/1)
      |> Enum.flat_map(fn text ->
        lower = String.downcase(text)
        Enum.filter(@overclaims, &String.contains?(lower, &1))
      end)
      |> Enum.uniq()
      |> Enum.map(&{:claim, &1})

    incomplete ++ claims
  end

  def fit_problems(_), do: [:not_a_map]

  defp nonblank?(text), do: is_binary(text) and String.trim(text) != ""

  defp strings(text) when is_binary(text), do: [text]
  defp strings(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&strings/1)
  defp strings(list) when is_list(list), do: Enum.flat_map(list, &strings/1)
  defp strings(_), do: []

  @doc false
  def build_fit_prompt(listing, profile) do
    jd = listing["jd_text"] || "No description provided."
    skills = profile.skills |> Enum.take(30) |> Enum.join(", ")
    families = Enum.join(profile.families, ", ")

    """
    You are a plain-spoken hiring advisor for one candidate. Read the job posting and
    say how the candidate fits it, using only the candidate's resume facts below.

    Candidate resume:
    Skills named in the resume: #{skills}
    Role families the resume covers: #{families}
    Seniority level (0 junior to 5 principal): #{profile.seniority}

    Bot Army (the candidate's own project, if the posting asks for related work):
    a fleet of Elixir/OTP bots on NATS, designed, built and operated by one person. Describe
    it as one person's project. Do not add metrics, team sizes or claims the posting or
    resume does not support.

    Rules:
    - A skill in the list is only a name. Do not say what the candidate built with it,
      what the tool does, or what scale it ran at, unless the resume facts above say so.
    - Do not write first-person claims of work ("I built", "I've been working on"). Describe
      the posting's problem, then name the matching skills.
    - Every match must be copied verbatim from the skills list. If nothing in the list
      matches a need, say so in paradigm_match instead of stretching a skill to fit.
    - Do not use words like global, large-scale, production or enterprise about the
      candidate's work. The posting may use them about its own system; that is not the candidate's record.

    Posting:
    Company: #{listing["company"]}
    Role: #{listing["role_title"]}
    JD: #{jd}

    Write:
    - detected_pain: what the team needs done, in the posting's own terms (2 to 4 items)
    - mapped_patterns: the resume skills that match those needs, verbatim from the list above
    - paradigm_match: one or two sentences on where the candidate fits, and where the fit is weak
    - attack_plan.hook: the first sentence of a cover letter for this role, naming the posting's
      problem and one matching skill, plain and specific
    - attack_plan.solution: the strongest evidence to bring to the interview, drawn only from the skills list
    - attack_plan.decree: one concrete next step before applying

    Output ONLY JSON with these keys: detected_pain, mapped_patterns, paradigm_match,
    attack_plan (hook, solution, decree).
    """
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
      # The reply from llm.request.chat carries `content`, `model_used`, `tokens`
      # and no `ok` key at all. This clause used to demand `%{"ok" => true}`, so a
      # perfectly good 3.1 s answer crashed the task with a CaseClauseError and
      # the translation was thrown away after the LLM had already written it.
      {:ok, reply} when is_map(reply) ->
        decode_reply(reply)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Turn an `llm.request.chat` reply into a translation, or say why not.

  Public and pure: the reply shapes are what break here, and the shapes are the
  one thing a test can check without a broker.

  A reply with no content, or content with no JSON in it, is an `:error`. It used
  to be a *success* carrying `%{"error" => ...}`, which stored a translation that
  said "could not parse JSON response" as if the strategist had written it.
  """
  def decode_reply(%{"ok" => false} = reply), do: {:error, reply["error"] || :unknown_error}

  def decode_reply(reply) do
    case content_of(reply) do
      nil -> {:error, :empty_reply}
      content when is_binary(content) -> decode_json(content)
      _ -> {:error, :empty_reply}
    end
  end

  @doc """
  Decode the JSON the model wrote, fenced or not.
  """
  def decode_json(content) when is_binary(content) do
    trimmed = String.trim(content)

    case Jason.decode(trimmed) do
      {:ok, _} = ok -> ok
      {:error, _} -> decode_outermost_object(trimmed)
    end
  end

  defp decode_outermost_object(text) do
    first =
      case :binary.match(text, "{") do
        {pos, _len} -> pos
        :nomatch -> nil
      end

    last =
      case :binary.matches(text, "}") do
        [] -> nil
        matches -> matches |> List.last() |> elem(0)
      end

    if is_integer(first) and is_integer(last) and last > first do
      text |> String.slice(first..last) |> Jason.decode()
    else
      {:error, :unparseable_reply}
    end
  end

  defp content_of(%{"data" => data}) when is_map(data), do: content_of(data)
  defp content_of(%{} = map), do: map["content"] || map["answer"] || map["text"]
  defp content_of(text) when is_binary(text), do: text
  defp content_of(_), do: nil
end
