defmodule BotArmyJobApplications.Handlers.RecommendationHandler do
  @moduledoc """
  Handles job listing recommendation requests.

  Two-phase workflow:
  1. Synchronous tag-overlap pre-filter (reply immediately with top 20 results)
  2. Async LLM semantic scoring (update listings in background, publish GTD inbox items for high scores)

  Subscribes to:
  - job.listings.recommend — Trigger recommendations (TUI or scheduled)
  - events.llm.completion with source_domain="job_recommendation" — LLM scoring results
  """

  require Logger

  alias BotArmyJobApplications.{
    ParadigmTranslator,
    RecommendationScorer,
    ListingStore,
    ResumeStore,
    NATS.Publisher
  }

  # A listing whose pain markers clear this score is worth translating, whatever
  # resume exists. Seven is the score the ingest path treats as high signal.
  @sovereign_threshold 7

  @doc """
  Handle recommend request from TUI or scheduler.

  Payload:
  ```json
  {
    "resume_id": "uuid",  // optional, defaults to first resume
    "limit": 20           // optional, defaults to 20
  }
  ```

  Synchronously returns tag-scored results immediately,
  then fires async LLM requests for each result.
  """
  def handle_recommend(message, reply_to, conn)
      when is_map(message) and is_binary(reply_to) and is_binary(reply_to) do
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(message)
    payload = message["payload"] || %{}

    case validate_recommend_payload(payload) do
      :ok ->
        process_recommendation_request(tenant_id, payload, reply_to, conn)

      {:error, reason} ->
        Logger.warning("Invalid recommend request: #{inspect(reason)}")
        reply_error(conn, reply_to, "Invalid request")
    end
  end

  defp process_recommendation_request(tenant_id, payload, reply_to, conn) do
    resume_id = Map.get(payload, "resume_id")
    limit = Map.get(payload, "limit", 20)

    case get_default_resume(tenant_id, resume_id) do
      {:ok, resume} ->
        fetch_and_score_listings(tenant_id, resume, limit, reply_to, conn)

      {:error, reason} ->
        Logger.error("Failed to fetch resume: #{inspect(reason)}")
        reply_error(conn, reply_to, "Resume not found")
    end
  end

  defp fetch_and_score_listings(tenant_id, resume, limit, reply_to, conn) do
    case listing_store().list(tenant_id, []) do
      {:ok, listings} ->
        score_and_reply_listings(listings, resume, limit, reply_to, conn)

      {:error, reason} ->
        Logger.error("Failed to fetch listings: #{inspect(reason)}")
        reply_error(conn, reply_to, "Failed to fetch listings")
    end
  end

  defp score_and_reply_listings(listings, resume, limit, reply_to, conn) do
    Logger.info(
      "handle_recommend: Resume has #{length(resume["skills"] || [])} skills and #{length(resume["roles"] || [])} roles"
    )

    scored_pairs = RecommendationScorer.shortlist(listings, resume, limit)
    recommendations = build_recommendations(scored_pairs, resume)

    reply_body =
      Jason.encode!(%{
        "ok" => true,
        "recommendations" => recommendations,
        "total_scored" => length(recommendations)
      })

    if conn do
      Gnat.pub(conn, reply_to, reply_body)
    end

    Logger.info(
      "Sent recommendations: #{length(recommendations)} scored (tag overlap), LLM enrichment in background"
    )

    fire_async_llm_requests(scored_pairs, resume)
  end

  defp build_recommendations(scored_pairs, resume) do
    Enum.map(scored_pairs, fn {listing, score} ->
      enrich_and_score_listing(listing, score, resume)
    end)
  end

  defp enrich_and_score_listing(listing, score, resume) do
    role_title = listing["role_title"]
    jd_text = listing["jd_text"]
    required_skills = extract_required_skills(jd_text)

    enriched_listing =
      Map.merge(listing, %{
        "seniority_level" => extract_seniority(role_title),
        "role_type" => extract_role_type(role_title),
        "salary_range" => listing["salary_range"] || extract_salary(jd_text),
        "location" => listing["location"] || extract_location(jd_text),
        "required_skills" => required_skills
      })

    target_match = matches_target_profile?(enriched_listing, resume)
    boosted_score = if target_match, do: score * 1.25, else: score

    %{
      "listing" => enriched_listing,
      "score" => (boosted_score * 100) |> Float.round(0) |> trunc(),
      "reason" => "Tag match",
      "target_match" => target_match
    }
  end

  def handle_recommend(_, _, _), do: :ok

  @doc """
  Handle LLM scoring response.

  Extracts listing_id and resume_id from source_metadata,
  parses score + reason, updates listing, pushes to GTD if >= 0.80.
  """
  def handle_llm_score_response(message) when is_map(message) do
    %{tenant_id: tenant_id, user_id: user_id} = BotArmyLibraryCore.Tenant.extract_context(message)
    source_metadata = message["source_metadata"] || %{}
    listing_id = source_metadata["listing_id"]
    resume_id = source_metadata["resume_id"]
    payload = message["payload"] || %{}

    case RecommendationScorer.parse_llm_score_response(payload["completion"] || "") do
      {:ok, score, reason} ->
        process_llm_score(
          tenant_id,
          listing_id,
          resume_id,
          score,
          reason,
          user_id
        )

      {:error, reason} ->
        Logger.warning("Failed to parse LLM score response: #{inspect(reason)}")
    end
  end

  def handle_llm_score_response(_), do: :ok

  defp process_llm_score(tenant_id, listing_id, resume_id, score, reason, user_id) do
    Logger.info(
      "LLM scored listing #{listing_id} (resume: #{resume_id}): #{(score * 100) |> trunc()}%"
    )

    case listing_store().update(tenant_id, listing_id, %{
           "recommendation_score" => score,
           "recommendation_reason" => reason,
           "scored_at" => NaiveDateTime.utc_now() |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
         }) do
      {:ok, listing} ->
        Logger.info(
          "Updated listing #{listing_id} with recommendation score: #{(score * 100) |> trunc()}%"
        )

        maybe_push_to_gtd(tenant_id, listing_id, listing, score, reason, resume_id, user_id)
        publish_recommendation_scored(listing, score, reason, tenant_id, user_id)

      {:error, reason} ->
        Logger.error("Failed to update listing #{listing_id}: #{inspect(reason)}")
    end
  end

  defp maybe_push_to_gtd(tenant_id, listing_id, listing, score, reason, resume_id, user_id) do
    if Application.get_env(:bot_army_job_applications, :enable_gtd_integration, true) do
      if score >= 0.80 and not (listing["gtd_pushed"] || false) do
        publish_gtd_task(listing, score, reason, resume_id, tenant_id, user_id)
        listing_store().update(tenant_id, listing_id, %{"gtd_pushed" => true})
      end
    end
  end

  @doc """
  Auto-score a newly ingested listing.

  Fired from IngestHandler after successful listing creation.
  Gets default resume and fires async LLM scoring request — but only for a
  listing the local ranking did not already reject; see
  `llm_scoring_worthwhile?/1`.
  The Sovereign Paradigm Translation is triggered separately, from the listing's
  own `sieve_score` — see `translate_if_high_signal/2`.
  """
  def score_listing_async(listing, tenant_id) when is_map(listing) do
    translate_if_high_signal(listing, tenant_id)
    fit_if_qualifies(listing, tenant_id)

    case llm_scoring_worthwhile?(listing) && get_default_resume(tenant_id, nil) do
      {:ok, resume} ->
        listing_id = listing["id"]
        resume_id = resume["id"]

        # Standard LLM scoring
        prompt = RecommendationScorer.build_llm_prompt(listing, resume)

        Logger.info("Firing async LLM recommendation request for listing #{listing_id}")

        Publisher.publish_llm_request_with_metadata(
          %{
            "text" => prompt,
            "prompt_id" => "job_recommendation_#{listing_id}"
          },
          "job_recommendation",
          nil,
          %{
            "listing_id" => listing_id,
            "resume_id" => resume_id
          }
        )

      {:error, reason} ->
        Logger.warning("Could not auto-score listing: #{inspect(reason)}")

      # The local ranking already answered, for free. A board fetch of a thousand
      # listings used to fire a thousand LLM recommendation requests, most for
      # roles scoring 1.6 out of 10 against the resume in PARA.
      false ->
        Logger.debug("Skipped LLM scoring: fit_score below threshold for #{listing["id"]}")
    end
  end

  @doc """
  Is an LLM recommendation request worth its round-trip?

  The local `fit_score` is computed during ingest and needs no model. When it is
  below `Scoring.threshold/0`, the listing has already been ranked and lost;
  asking a model to rank it again spends a queue slot to reach the same verdict.
  An unmeasured listing (no resume profile loadable) is still sent: there the
  local number does not exist, so the LLM is the only judge available.
  """
  def llm_scoring_worthwhile?(listing) when is_map(listing) do
    case listing["fit_score"] do
      nil -> true
      score when is_number(score) -> score >= BotArmyJobApplications.Scoring.threshold()
      _ -> true
    end
  end

  def llm_scoring_worthwhile?(_), do: false

  @doc """
  Is this listing's pain-marker score high enough to be worth a translation?

  Public and pure so the threshold can be asserted without a broker, an LLM or
  a database. A string, a float or a missing score is not a high signal: only an
  integer clears the bar, because a producer that sent `"8"` was not measuring
  the same thing the translator ranks.
  """
  def high_signal?(listing) when is_map(listing) do
    sieve_score = listing["sieve_score"]
    is_integer(sieve_score) and sieve_score >= @sovereign_threshold
  end

  def high_signal?(_), do: false

  @doc """
  Trigger the Sovereign Paradigm Translation when the listing carries a high
  pain-marker score.

  This used to live inside the `{:ok, resume}` branch of `score_listing_async/2`,
  which made the translation depend on a resume existing: a fresh install, or any
  tenant whose resume was archived, scored nothing and therefore translated
  nothing, even for a listing that named its own pain markers. Sieve score is a
  property of the listing (see `signals/sovereign_signals.md`); the resume only
  decides whether the *match* is worth a sentence.
  """
  def translate_if_high_signal(listing, tenant_id) when is_map(listing) do
    if high_signal?(listing) do
      listing_id = listing["id"]
      sieve_score = listing["sieve_score"]

      Logger.info(
        "Listing #{listing_id} is high-signal (sieve_score: #{sieve_score}). Triggering Paradigm Translation."
      )

      Task.start(fn ->
        case ParadigmTranslator.translate(listing) do
          {:ok, translation} ->
            handle_translation_success(listing, translation, tenant_id)

          {:error, reason} ->
            Logger.error(
              "Paradigm translation failed for listing #{listing_id}: #{inspect(reason)}"
            )
        end
      end)
    else
      :ok
    end
  end

  def translate_if_high_signal(_listing, _tenant_id), do: :ok

  defp handle_translation_success(listing, translation, tenant_id) do
    with {:ok, _stored} <- persist_translation(listing, translation, tenant_id) do
      # Push high-fidelity signal to GTD. Only the ingest path does this: the
      # signal means "this listing is worth looking at", not "a plan exists", so
      # pressing Synthesize again must not post another inbox item.
      publish_sovereign_signal(listing, translation, tenant_id)
    end
  end

  @doc """
  Persist a translation and announce it on `events.job.listing.synthesized`.

  `synthesized_at` is stamped here so the column has a writer: a "when was this
  synthesized" field with no writer is a null that looks like "not ready yet"
  forever.
  """
  def persist_translation(listing, translation, tenant_id) do
    listing_id = listing["id"]

    case listing_store().update(tenant_id, listing_id, %{
           "paradigm_translation" => keep_fit(translation, tenant_id, listing_id),
           "synthesized_at" => DateTime.utc_now() |> DateTime.to_naive()
         }) do
      {:ok, stored} ->
        Logger.info("Stored paradigm translation for listing #{listing_id}")
        Publisher.publish(translation_event(listing, translation, tenant_id))
        {:ok, stored}

      {:error, reason} ->
        Logger.error("Failed to store translation for listing #{listing_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  The fit voice, kept under `"fit"` in the same translation map as the sovereign one.

  A sovereign write is a whole-map replace, so it keeps whatever `"fit"` is stored
  right now. Both the read and the write go to the store, not to the listing a
  caller was handed, so a fit write that lands between them is not lost.
  """
  def keep_fit(translation, tenant_id, listing_id) when is_map(translation) do
    case stored_translation(tenant_id, listing_id)["fit"] do
      fit when is_map(fit) -> Map.put(translation, "fit", fit)
      _ -> translation
    end
  end

  @doc "Store the fit translation beside the sovereign one, without touching it."
  def persist_fit(listing, fit, tenant_id) do
    listing_id = listing["id"]
    stamped = Map.put(fit, "at", DateTime.utc_now() |> DateTime.to_iso8601())

    merged =
      tenant_id
      |> stored_translation(listing_id)
      |> Map.put("fit", stamped)

    listing_store().update(tenant_id, listing_id, %{"paradigm_translation" => merged})
  end

  @doc """
  Translate a listing in the fit voice when it is worth a look: an integer fit score
  at or above the radar threshold, and no fit translation stored yet.

  Public and pure in its gate (`fit_qualifies?/2`) so the rule is assertable without
  an LLM or a store. The fit translation does not publish a GTD signal; that is the
  sovereign path's job, and doing it here would post every fit listing to the inbox.
  """
  def fit_if_qualifies(listing, tenant_id) when is_map(listing) do
    # Check the score before reading the store: most listings never qualify, and an
    # ingest should not pay a read for each of them.
    if fit_score_clears?(listing) and
         fit_qualifies?(listing, stored_translation(tenant_id, listing["id"])) do
      Task.start(fn -> translate_fit_now(listing, tenant_id) end)
    end

    :ok
  end

  def fit_if_qualifies(_listing, _tenant_id), do: :ok

  @doc "The gate for a fit translation. Pure: takes the listing and what is stored."
  def fit_qualifies?(listing, stored) when is_map(listing) and is_map(stored) do
    fit_score_clears?(listing) and not is_map(stored["fit"])
  end

  def fit_qualifies?(_listing, _stored), do: false

  defp fit_score_clears?(listing) do
    score = listing["fit_score"]
    is_integer(score) and score >= BotArmyJobApplications.Scoring.threshold()
  end

  @doc """
  Run the fit translation now and store it. Answers `{:ok, fit}` or `{:error, reason}`.
  Shared by the ingest trigger and the backfill door.
  """
  def translate_fit_now(listing, tenant_id) do
    with {:ok, profile} <- BotArmyJobApplications.Scoring.profile(),
         {:ok, fit} <- ParadigmTranslator.translate_fit(listing, profile),
         {:ok, _stored} <- persist_fit(listing, fit, tenant_id) do
      {:ok, fit}
    else
      {:error, {:fit_rejected, _} = reason} ->
        # The model overclaimed. Whatever fit is stored now is the same kind of text,
        # so clear it rather than leave it on the page.
        clear_fit(listing, tenant_id)
        Logger.warning("Fit translation rejected for #{listing["id"]}: #{inspect(reason)}")
        {:error, reason}

      {:error, reason} ->
        Logger.warning("Fit translation not stored for #{listing["id"]}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp clear_fit(listing, tenant_id) do
    stored = stored_translation(tenant_id, listing["id"])

    if Map.has_key?(stored, "fit") do
      listing_store().update(tenant_id, listing["id"], %{
        "paradigm_translation" => Map.delete(stored, "fit")
      })
    else
      :ok
    end
  end

  @doc """
  Backfill the fit translation for qualifying listings already in the store.

  Runs one listing at a time, so a slow local model never has a queue of them. `force`
  re-translates listings that already have one. Answers how many were attempted.
  """
  def fit_backfill(tenant_id, limit, force?) do
    case listing_store().list(tenant_id, limit: limit) do
      {:ok, stored_listings} ->
        backfill_listings(stored_listings, tenant_id, force?)

      {:error, reason} ->
        Logger.warning("Fit backfill could not list: #{inspect(reason)}")
        0
    end
  end

  defp backfill_listings(stored_listings, tenant_id, force?) do
    candidates =
      Enum.filter(stored_listings, fn listing ->
        stored = stored_translation(tenant_id, listing["id"])

        if force? do
          fit_qualifies?(listing, Map.delete(stored, "fit"))
        else
          fit_qualifies?(listing, stored)
        end
      end)

    Enum.each(candidates, fn listing ->
      translate_fit_now(listing, tenant_id)
    end)

    length(candidates)
  end

  defp stored_translation(tenant_id, listing_id) do
    case listing_store().get(tenant_id, listing_id) do
      {:ok, %{"paradigm_translation" => t}} when is_map(t) -> t
      _ -> %{}
    end
  end

  @doc """
  Run the translator now, for the `job.listing.synthesize` door.

  Answers `{:ok, translation}` or `{:error, reason}`; does not publish a GTD
  signal (see `handle_translation_success/3`).
  """
  def synthesize_listing(listing, tenant_id) do
    case translator_module().translate(listing) do
      {:ok, translation} ->
        with {:ok, _stored} <- persist_translation(listing, translation, tenant_id) do
          {:ok, translation}
        end

      {:error, reason} ->
        Logger.warning("Synthesis failed for listing #{listing["id"]}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  The module the synthesize path calls.

  Public so a missing alias is a failing test instead of a runtime crash: the
  bare alias `ParadigmTranslator` compiled to `Elixir.ParadigmTranslator`, which
  does not exist, so every `force: true` synthesize raised `UndefinedFunctionError`
  after the caller had already been told `status: "started"`. The compiler warns
  about this; the release does not treat warnings as errors.
  """
  def translator_module, do: ParadigmTranslator

  @doc """
  What should a Synthesize click do? Public and pure so the answer is assertable
  without a provider: re-running the model costs 3-60 s, so an existing answer is
  kept unless the caller explicitly forces it.
  """
  def synthesis_plan(listing, force?) do
    case {force?, listing["paradigm_translation"], listing["synthesized_at"]} do
      {false, translation, synthesized_at} when is_map(translation) and translation != %{} ->
        {:already_synthesized, synthesized_at}

      _ ->
        :start
    end
  end

  @doc "The `events.job.listing.synthesized` event, public so its shape is assertable."
  def translation_event(listing, translation, tenant_id) do
    %{
      "event" => "job.listing.synthesized",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => node() |> Atom.to_string(),
      "triggered_by" => "job_bot",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "payload" => %{
        "listing_id" => listing["id"],
        "company" => listing["company"],
        "role_title" => listing["role_title"],
        "sieve_score" => listing["sieve_score"],
        "paradigm_translation" => translation
      }
    }
  end

  defp publish_sovereign_signal(listing, translation, tenant_id) do
    listing |> sovereign_signal_event(translation, tenant_id) |> Publisher.publish()
  end

  @doc """
  A `gtd.task.create` envelope for a paradigm translation.

  This was a `gtd.inbox.add` carrying one sentence —
  `"🎯 Sovereign Signal: Acme — Platform Engineer. Match: …"` — which left GTD
  to recover the company, the role and the match with an LLM call. The handler
  already has all three, plus the detected pain and the attack plan; it states
  them, and the task lands under one name every time.

  Public so the payload can be asserted without a broker. `triggered_by` must be
  a member of the `triggered_by.json` enum; `"job_bot"` is the one naming this
  bot, and `"job_applications.paradigm_translator"` was a description rather than
  an enum member.
  """
  def sovereign_signal_event(listing, translation, tenant_id) do
    %{
      "event" => "gtd.task.create",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => node() |> Atom.to_string(),
      "triggered_by" => "job_bot",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "payload" => %{
        "title" => sovereign_signal_title(listing),
        "description" => sovereign_signal_description(listing, translation),
        # Inbox, not `next_action`: a signal is a fact about a listing, and a
        # human decides whether it deserves the hours an application costs.
        "status" => "inbox",
        "priority" => "normal",
        "project_id" => "_inbox",
        "labels" => ["job_sovereign_signal"],
        "source" => "sovereign_signal",
        "source_metadata" => %{
          "listing_id" => listing["id"],
          "company" => listing["company"],
          "role" => listing["role_title"],
          "paradigm_match" => translation["paradigm_match"],
          "detected_pain" => translation["detected_pain"],
          "attack_plan" => translation["attack_plan"]
        }
      }
    }
  end

  @doc "The signal's title: whose role, and which door it came through."
  @spec sovereign_signal_title(map()) :: String.t()
  def sovereign_signal_title(listing) do
    "Sovereign signal: #{listing["company"]} — #{listing["role_title"]}"
  end

  @doc """
  The signal's body: the match, the pain it names, the plan, then the job page.

  The plan is a map with `hook` / `solution` / `decree`; each present line is
  kept, because the point of a sovereign signal is that a reader can act on the
  plan without opening anything else.
  """
  @spec sovereign_signal_description(map(), map()) :: String.t()
  def sovereign_signal_description(listing, translation) do
    plan = translation["attack_plan"] || %{}
    plan = if is_map(plan), do: plan, else: %{}

    [
      labelled("Match", translation["paradigm_match"]),
      labelled("Detected pain", pains(translation["detected_pain"])),
      labelled("Hook", plan["hook"]),
      labelled("Solution", plan["solution"]),
      labelled("Decree", plan["decree"]),
      url_line(listing["jd_url"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp labelled(_label, nil), do: nil
  defp labelled(_label, ""), do: nil
  defp labelled(label, value) when is_binary(value), do: "#{label}: #{value}"
  defp labelled(label, value), do: "#{label}: #{inspect(value)}"

  defp pains(nil), do: ""
  defp pains(pains) when is_list(pains), do: pains |> Enum.reject(&is_nil/1) |> Enum.join(", ")
  defp pains(pain) when is_binary(pain), do: pain
  defp pains(other), do: inspect(other)

  defp url_line(url) when is_binary(url) and url != "", do: url
  defp url_line(_url), do: nil

  def score_listing_async(_), do: :ok

  @doc """
  Re-score all listings using the most recently updated resume.

  Called after resume.update to apply new location preferences or salary floor.
  Uses Task.start to run asynchronously without blocking the caller.
  """
  def rescore_all do
    Task.start(fn ->
      Logger.info("rescore_all: triggered by resume update")

      tenant_id = tenant_id()

      case resume_store().list(tenant_id) do
        {:ok, [resume | _]} ->
          case listing_store().list(tenant_id) do
            {:ok, listings} ->
              Logger.info(
                "rescore_all: re-scoring #{length(listings)} listings with updated resume"
              )

              scored_pairs = RecommendationScorer.shortlist(listings, resume, 20)
              fire_async_llm_requests(scored_pairs, resume)

            {:error, reason} ->
              Logger.error("rescore_all: failed to fetch listings: #{inspect(reason)}")
          end

        {:ok, []} ->
          Logger.warning("rescore_all: no resumes found, skipping")

        {:error, reason} ->
          Logger.error("rescore_all: failed to fetch resume: #{inspect(reason)}")
      end
    end)

    :ok
  end

  # Seniority and role type extraction for recommendations

  @seniority_patterns [
    {~r/\b(intern|internship)\b/i, "Intern"},
    {~r/\b(junior|jr\.?|entry.?level|associate)\b/i, "Junior"},
    {~r/\b(staff)\b/i, "Staff"},
    {~r/\b(principal)\b/i, "Principal"},
    {~r/\b(senior|sr\.?|lead)\b/i, "Senior"},
    {~r/\b(director)\b/i, "Director"},
    {~r/\b(manager|mgr)\b/i, "Manager"}
  ]

  defp extract_seniority(nil), do: nil

  defp extract_seniority(role_title) when is_binary(role_title) do
    case Enum.find(@seniority_patterns, fn {pattern, _} -> Regex.match?(pattern, role_title) end) do
      {_, level} -> level
      nil -> nil
    end
  end

  defp extract_seniority(_), do: nil

  @role_type_patterns [
    {~r/\b(devops|sre|platform|infrastructure|infra|reliability)\b/i, "Infrastructure"},
    {~r/\b(data scientist|data engineer|ml|machine learning|ai|analytics)\b/i, "Data/ML"},
    {~r/\b(security|appsec|devsecops)\b/i, "Security"},
    {~r/\b(product manager|product owner|pm\b)\b/i, "Product"},
    {~r/\b(designer|ux|ui|frontend)\b/i, "Design"},
    {~r/\b(engineer|developer|programmer|sde|swe|software)\b/i, "Engineering"},
    {~r/\b(manager|director|vp|head of)\b/i, "Management"}
  ]

  defp extract_role_type(nil), do: nil

  defp extract_role_type(role_title) when is_binary(role_title) do
    case Enum.find(@role_type_patterns, fn {pattern, _} -> Regex.match?(pattern, role_title) end) do
      {_, type} -> type
      nil -> nil
    end
  end

  defp extract_role_type(_), do: nil

  # Salary and location extraction from JD text

  @salary_patterns [
    # $100k-$150k or 100k-150k
    ~r/\$?([\d,]+)\s*(?:k|K)\s*-\s*\$?([\d,]+)\s*(?:k|K)/,
    # $100k per year
    ~r/\$?([\d,]+)\s*(?:k|K)\s*(?:per|p\/|\/)/,
    # $100,000 - $150,000
    ~r/\$?([\d,]+)(?:,\d{3})\s*-\s*\$?([\d,]+)(?:,\d{3})/
  ]

  defp extract_salary(jd_text) when is_binary(jd_text) and jd_text != "" do
    case Enum.find_value(@salary_patterns, fn pattern ->
           case Regex.scan(pattern, jd_text) do
             [[match | _]] -> match
             [[_, min, max | _]] -> "#{min}k-#{max}k"
             _ -> nil
           end
         end) do
      nil -> nil
      salary -> %{"range" => salary}
    end
  end

  defp extract_salary(_), do: nil

  defp extract_location(jd_text) when is_binary(jd_text) and jd_text != "" do
    cond do
      Regex.match?(~r/remote/i, jd_text) ->
        %{"type" => "remote"}

      Regex.match?(~r/hybrid/i, jd_text) ->
        %{"type" => "hybrid"}

      true ->
        case Regex.scan(~r/\b([A-Z][a-z]+),\s*([A-Z]{2})\b/, jd_text) do
          [[city, state] | _] -> %{"city" => city, "state" => state}
          _ -> nil
        end
    end
  end

  defp extract_location(_), do: nil

  # Required skills extraction from JD text
  # Looks for common infrastructure/platform/mlops keywords

  @required_skills [
    {"terraform", "Terraform"},
    {"kubernetes", "Kubernetes"},
    {"docker", "Docker"},
    {"aws", "AWS"},
    {"gcp", "Google Cloud"},
    {"azure", "Azure"},
    {"golang", "Go"},
    {"rust", "Rust"},
    {"python", "Python"},
    {"distributed systems", "Distributed Systems"},
    {"microservices", "Microservices"},
    {"devops", "DevOps"},
    {"ci/cd", "CI/CD"},
    {"helm", "Helm"},
    {"prometheus", "Prometheus"},
    {"grafana", "Grafana"},
    {"linux", "Linux"},
    {"bash", "Bash"},
    {"sql", "SQL"},
    {"postgresql", "PostgreSQL"}
  ]

  defp extract_required_skills(jd_text) when is_binary(jd_text) and jd_text != "" do
    lower_text = String.downcase(jd_text)

    found_skills =
      @required_skills
      |> Enum.filter(fn {keyword, _label} -> String.contains?(lower_text, keyword) end)
      |> Enum.map(fn {_keyword, label} -> label end)

    case found_skills do
      [] -> nil
      skills -> skills
    end
  end

  defp extract_required_skills(_), do: nil

  # Target profile matching: checks if listing matches resume's target preferences
  defp matches_target_profile?(listing, resume) do
    identity = resume["identity"] || %{}
    target_seniority = parse_preference_string(identity["target_seniority"])
    target_roles = parse_preference_string(identity["target_roles"])
    target_skills = parse_preference_string(identity["target_skills"])
    location_prefs = parse_preference_string(identity["location_preferences"])

    # If no target preferences set, listing does not match (return false, not a special match)
    if Enum.empty?(target_seniority) and Enum.empty?(target_roles) and
         Enum.empty?(target_skills) and Enum.empty?(location_prefs) do
      false
    else
      role_title = listing["role_title"] || ""
      listing_seniority = listing["seniority_level"]
      listing_skills = listing["required_skills"] || []
      listing_location = listing["location"] || %{}

      seniority_match = Enum.empty?(target_seniority) or listing_seniority in target_seniority

      role_match =
        Enum.empty?(target_roles) or
          Enum.any?(target_roles, fn target_role ->
            String.contains?(String.downcase(role_title), String.downcase(target_role))
          end)

      skill_match =
        Enum.empty?(target_skills) or
          Enum.any?(target_skills, fn target_skill ->
            Enum.any?(listing_skills, fn skill ->
              String.contains?(String.downcase(skill), String.downcase(target_skill))
            end)
          end)

      location_match =
        Enum.empty?(location_prefs) or matches_location?(listing_location, location_prefs)

      seniority_match and role_match and skill_match and location_match
    end
  end

  # Parse newline-separated preference string into trimmed list
  defp parse_preference_string(nil), do: []
  defp parse_preference_string(""), do: []

  defp parse_preference_string(str) when is_binary(str) do
    str
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_preference_string(_), do: []

  # Check if listing location matches any location preference
  defp matches_location?(listing_location, location_prefs) when is_map(listing_location) do
    location_type = Map.get(listing_location, "type", "")
    location_city = Map.get(listing_location, "city", "") |> String.downcase()
    location_state = Map.get(listing_location, "state", "") |> String.downcase()

    Enum.any?(location_prefs, fn pref ->
      pref_lower = String.downcase(pref)

      cond do
        pref_lower == "remote" ->
          location_type == "remote"

        pref_lower == "hybrid" ->
          location_type == "hybrid"

        String.contains?(pref_lower, ",") ->
          # Handle "City, ST" format
          [pref_city, pref_state] = pref_lower |> String.split(",") |> Enum.map(&String.trim/1)

          location_city == String.downcase(pref_city) and
            location_state == String.downcase(pref_state)

        true ->
          # Partial match on city name
          String.contains?(location_city, pref_lower) or
            String.contains?(location_state, pref_lower)
      end
    end)
  end

  defp matches_location?(_, _), do: false

  # Private helpers

  defp validate_recommend_payload(payload) when is_map(payload) do
    # All fields optional
    :ok
  end

  defp validate_recommend_payload(_), do: {:error, "payload must be a map"}

  defp get_default_resume(tenant_id, resume_id) when is_binary(resume_id) do
    resume_store().get(tenant_id, resume_id)
  end

  defp get_default_resume(tenant_id, _) do
    case resume_store().list(tenant_id) do
      {:ok, resumes} when is_list(resumes) and resumes != [] ->
        # Return first resume (already a map from store)
        {:ok, List.first(resumes)}

      {:ok, _} ->
        {:error, :no_resumes}

      error ->
        error
    end
  end

  defp fire_async_llm_requests(scored_pairs, resume) do
    Logger.info("fire_async_llm_requests: starting, #{length(scored_pairs)} listings to score")

    Enum.each(scored_pairs, fn {listing, _score} ->
      listing_id = listing["id"]
      resume_id = resume["id"]

      try do
        prompt = RecommendationScorer.build_llm_prompt(listing, resume)

        Logger.info("Publishing LLM request for listing #{listing_id} with resume #{resume_id}")

        result =
          Publisher.publish_llm_request_with_metadata(
            %{
              "text" => prompt,
              "prompt_id" => "job_recommendation_#{listing_id}"
            },
            "job_recommendation",
            nil,
            %{
              "listing_id" => listing_id,
              "resume_id" => resume_id
            }
          )

        Logger.info("Published LLM request result: #{inspect(result)}")
      rescue
        e ->
          Logger.error("Error publishing LLM request for listing #{listing_id}: #{inspect(e)}")
      end
    end)

    Logger.info("fire_async_llm_requests: completed")
  end

  defp reply_error(conn, reply_to, message) do
    response = Jason.encode!(%{"ok" => false, "error" => message})
    if conn, do: Gnat.pub(conn, reply_to, response)
  end

  defp publish_gtd_task(listing, score, reason, resume_id, tenant_id, user_id) do
    listing
    |> gtd_task_event(score, reason, resume_id, tenant_id, user_id)
    |> Publisher.publish()
  end

  @doc """
  A `gtd.task.create` envelope for a listing the LLM scored above 0.80.

  This was a `gtd.inbox.add` carrying `"Job match: Acme — Platform Engineer
  (84% match). <reason>"`, which cost a parse to recover facts the handler
  already had, and let the parser name the task. It says them instead; the
  reason the model gave is the description's first line, and the listing's URL
  is the last.
  """
  @spec gtd_task_event(
          map(),
          number(),
          String.t() | nil,
          String.t() | nil,
          String.t(),
          String.t()
        ) ::
          map()
  def gtd_task_event(listing, score, reason, resume_id, tenant_id, user_id) do
    %{
      "event" => "gtd.task.create",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => node() |> Atom.to_string(),
      "triggered_by" => "job_applications.recommendation",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "user_id" => user_id,
      "payload" => %{
        "title" => gtd_task_title(listing, score),
        "description" => gtd_task_description(listing, reason),
        "status" => "inbox",
        "priority" => "normal",
        "project_id" => "_inbox",
        "labels" => ["job_recommendation"],
        "source" => "job_recommendation",
        "source_metadata" => %{
          "listing_id" => listing["id"],
          "resume_id" => resume_id,
          "company" => listing["company"],
          "role" => listing["role_title"],
          "score" => score
        }
      }
    }
  end

  @doc "The recommendation's title: the role, and how strongly the model rated it."
  @spec gtd_task_title(map(), number()) :: String.t()
  def gtd_task_title(listing, score) do
    percent = (score * 100) |> Float.round(0) |> trunc()
    "Job match: #{listing["company"]} — #{listing["role_title"]} (#{percent}%)"
  end

  @doc "The recommendation's body: the model's reason, then the job page."
  @spec gtd_task_description(map(), String.t() | nil) :: String.t()
  def gtd_task_description(listing, reason) do
    [reason, url_line(listing["jd_url"])]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp publish_recommendation_scored(listing, score, reason, tenant_id, user_id) do
    event = %{
      "event" => "job.listing.recommendation_scored",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => node() |> Atom.to_string(),
      "triggered_by" => "job_applications.recommendation",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "user_id" => user_id,
      "payload" => %{
        "listing_id" => listing["id"],
        "score" => score,
        "reason" => reason
      }
    }

    Publisher.publish(event)
  end

  defp listing_store do
    Application.get_env(:bot_army_job_applications, :listing_store, ListingStore)
  end

  defp resume_store do
    Application.get_env(:bot_army_job_applications, :resume_store, ResumeStore)
  end

  defp tenant_id,
    do: System.get_env("BOT_ARMY_TENANT_ID", "00000000-0000-0000-0000-000000000001")
end
