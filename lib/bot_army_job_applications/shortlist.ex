defmodule BotArmyJobApplications.Shortlist do
  @moduledoc """
  Turns the radar's pile into a handful of GTD inbox items.

  Measured 2026-12-13: 2,521 listings, 0 with a location, 0 with a salary, and
  `gtd_pushed: false` on every one. The radar could rank but never queued: the
  only path into GTD was the LLM recommendation score at `>= 0.80`, which needs
  an LLM round-trip per listing and had never fired.

  So the shortlist ranks on what is already measured and states what it does not
  know:

    * `fit_score` — this bot's own ranking against the PARA resumes. A listing
      with no number is never shortlisted; "not measured" is not a low score.
    * location — a Denver candidate can take a Colorado or remote role. A role
      that states another city onsite is dropped, because recommending a job in
      New York is not a next action. A listing whose location nobody captured is
      kept and says so, rather than being silently dropped.
    * pay — a stated annual range adds to the rank. An unstated one does not
      count as zero, and the item says "no comp posted".

  Each push marks the listing `gtd_pushed`, so a second run queues new work
  instead of repeating the first.
  """

  @default_limit 5
  @default_min_fit 7.0
  @max_limit 25

  # Denver and the Front Range: a commute, not a relocation.
  @local_terms ["denver", "boulder", "colorado", "golden", "littleton", "aurora", "fort collins"]
  @remote_terms ["remote", "anywhere", "distributed", "worldwide"]

  # "Remote" is not a place a Denver candidate can be. Measured 2026-12-14: 868
  # of 3,588 listings said remote, and 233 of those said remote from Canada,
  # Brazil, Singapore, EMEA or APAC only. Word boundaries, because "India" is
  # not "Indiana" and "UK" is not a substring of "Kentucky".
  @abroad ~r/\b(?:canada|toronto|vancouver|montreal|ontario|mexico|brazil|colombia|argentina|chile|peru|uruguay|korea|seoul|japan|tokyo|india|bangalore|singapore|australia|sydney|melbourne|zealand|auckland|london|england|scotland|ireland|dublin|germany|berlin|munich|netherlands|amsterdam|france|paris|spain|madrid|portugal|lisbon|poland|warsaw|sweden|stockholm|switzerland|zurich|israel|austria|vienna|denmark|copenhagen|norway|oslo|finland|helsinki|czech|prague|romania|hungary|greece|turkey|dubai|uae|saudi|china|beijing|shanghai|taiwan|taipei|philippines|vietnam|thailand|indonesia|malaysia|africa|nigeria|kenya|egypt|europe|emea|apac|latam|uk|eu)\b/i

  # A foreign city that also states the United States is still reachable.
  @home ~r/\b(?:united states|usa|us|u\.s\.|america|americas|nationwide)\b/i

  @doc """
  Rank listings for the shortlist.

  Options: `:limit` (default #{@default_limit}, capped at #{@max_limit}),
  `:min_fit` (default #{@default_min_fit}), `:location_terms` (overrides the
  Front Range list), `:include_anywhere` (also shortlist roles that state
  another city onsite), `:force` (ignore the `gtd_pushed` flag).
  """
  @spec rank([map()], keyword()) :: [map()]
  def rank(listings, opts \\ []) when is_list(listings) do
    min_fit = Keyword.get(opts, :min_fit, @default_min_fit)
    limit = opts |> Keyword.get(:limit, @default_limit) |> clamp_limit()

    listings
    |> Enum.filter(&eligible?(&1, min_fit, opts))
    |> Enum.map(&scored/1)
    |> Enum.sort_by(fn %{listing: l, rank: rank} ->
      {-rank, to_string(l["company"]), to_string(l["role_title"])}
    end)
    |> Enum.take(limit)
    |> Enum.with_index(1)
    |> Enum.map(fn {%{listing: listing, rank: rank, where: where}, position} ->
      %{position: position, rank: rank, where: where, listing: listing}
    end)
  end

  @doc "One line a human can act on without opening the listing."
  @spec item_text(map()) :: String.t()
  def item_text(listing) when is_map(listing) do
    facts =
      [
        fit_phrase(listing),
        pay_phrase(listing["salary_range"]),
        place_phrase(listing)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    case facts do
      "" -> "Apply: #{listing["company"]} — #{listing["role_title"]}"
      facts -> "Apply: #{listing["company"]} — #{listing["role_title"]} (#{facts})"
    end
  end

  @doc """
  A `gtd.task.create` envelope for one shortlisted listing.

  This was a `gtd.inbox.add` carrying one free-text line, which left GTD to
  parse it with an LLM. Two things came of that, both measured on 2026-12-14:

    * the fleet runs two `llm_proxy` instances (air and mini), each with a plain
      subscription to `llm.response.parse`, so one inbox item produced two
      `events.llm.response.parsed` and GTD created two tasks per listing;
    * the parse decided the title, so the same listing landed as
      "Anthropic — Staff+ Software Engineer, Data Infrastructure" or
      "Staff+ Software Engineer, Data Infrastructure at Anthropic" depending on
      which parser answered first.

  The shortlist already has the company, the role, the pay, the place and the
  URL. It states them, and GTD creates exactly one task.
  """
  @spec task_event(map(), String.t(), String.t()) :: map()
  def task_event(listing, tenant_id, user_id) when is_map(listing) do
    %{
      "event" => "gtd.task.create",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => node() |> Atom.to_string(),
      "triggered_by" => "job_applications.shortlist",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "user_id" => user_id,
      "payload" => %{
        "title" => task_title(listing),
        "description" => task_description(listing),
        "status" => "inbox",
        "priority" => "normal",
        "project_id" => "_inbox",
        "labels" => ["job_shortlist"],
        "source" => "job_shortlist",
        "source_metadata" => source_metadata(listing)
      }
    }
  end

  @doc "The task's one-line title: what to do, and for whom."
  @spec task_title(map()) :: String.t()
  def task_title(listing) when is_map(listing) do
    "Apply: #{listing["company"]} — #{listing["role_title"]}"
  end

  @doc "The task's body: the facts that decided the rank, then the job page."
  @spec task_description(map()) :: String.t()
  def task_description(listing) when is_map(listing) do
    facts =
      [
        fit_phrase(listing),
        pay_phrase(listing["salary_range"]),
        place_phrase(listing)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    case listing["jd_url"] do
      url when is_binary(url) and url != "" -> facts <> "\n" <> url
      _ -> facts
    end
  end

  @doc "What the task points back at, so a task can be traced to its listing."
  @spec source_metadata(map()) :: map()
  def source_metadata(listing) when is_map(listing) do
    %{
      "listing_id" => listing["id"],
      "company" => listing["company"],
      "role" => listing["role_title"],
      "fit_score" => listing["fit_score"],
      "salary_range" => listing["salary_range"],
      "location" => listing["location"],
      "jd_url" => listing["jd_url"]
    }
  end

  @doc "Where a listing would be done from: `:colorado`, `:remote`, `:unknown` or `:elsewhere`."
  @spec place(map() | nil) :: :colorado | :remote | :unknown | :elsewhere
  def place(nil), do: :unknown

  def place(location) when is_map(location) do
    names = location_names(location)
    remote = location["remote"] == true
    haystack = Enum.join(names, " ") |> String.downcase()

    cond do
      haystack == "" and remote -> :remote
      haystack == "" -> :unknown
      String.contains?(haystack, @local_terms) -> :colorado
      abroad?(haystack) -> :elsewhere
      remote or String.contains?(haystack, @remote_terms) -> :remote
      true -> :elsewhere
    end
  end

  def place(_), do: :unknown

  defp eligible?(listing, min_fit, opts), do: is_nil(ineligibility(listing, min_fit, opts))

  @doc """
  Why a listing is not in the shortlist, or `nil` when it is.

  Public and pure so an empty push can be explained instead of looking like an
  empty radar. "Nothing measured", "measured and low", "already in the queue" and
  "this job is in another city" are four different answers, and only one of them
  means the radar is short of work.
  """
  @spec ineligibility(term(), number(), keyword()) ::
          nil | :unmeasured | :below_min_fit | :already_pushed | :elsewhere
  def ineligibility(listing, min_fit, opts \\ [])

  def ineligibility(listing, min_fit, opts) when is_map(listing) do
    fit = listing["fit_score"]

    cond do
      not is_number(fit) ->
        :unmeasured

      fit < min_fit ->
        :below_min_fit

      not Keyword.get(opts, :force, false) and listing["gtd_pushed"] == true ->
        :already_pushed

      not Keyword.get(opts, :include_anywhere, false) and place(listing["location"]) == :elsewhere ->
        :elsewhere

      true ->
        nil
    end
  end

  def ineligibility(_listing, _min_fit, _opts), do: :unmeasured

  @doc """
  The shortlist plus the count of every reason a listing was left out.

  The radar answers with 3,588 listings and a push that returns five names is
  the same reply as a push that returns none, unless the reply says how many
  were measured and why the rest were skipped.
  """
  @spec explain([map()], keyword()) :: %{map() => term()}
  def explain(listings, opts \\ []) when is_list(listings) do
    min_fit = Keyword.get(opts, :min_fit, @default_min_fit)

    counts =
      Enum.reduce(
        listings,
        %{eligible: 0, unmeasured: 0, below_min_fit: 0, already_pushed: 0, elsewhere: 0},
        fn listing, acc ->
          Map.update!(acc, ineligibility(listing, min_fit, opts) || :eligible, &(&1 + 1))
        end
      )

    Map.merge(counts, %{
      considered: length(listings),
      min_fit: min_fit,
      ranked: rank(listings, opts)
    })
  end

  defp scored(listing) do
    where = place(listing["location"])
    %{listing: listing, rank: rank_of(listing, where), where: where}
  end

  # Fit dominates, because it is the only number measured against the resume.
  # Place and pay break ties among equally good fits: a Colorado role at the
  # same fit beats one that needs a relocation, and a stated range beats silence
  # but never outweighs fit.
  defp rank_of(listing, where) do
    listing["fit_score"] + place_bonus(where) + pay_bonus(listing["salary_range"])
  end

  defp place_bonus(:colorado), do: 2.0
  defp place_bonus(:remote), do: 1.5
  defp place_bonus(_), do: 0.0

  # Only dollars. One Cohere posting in Seoul states 230,000,000 KRW and read as
  # a $230M salary: the floor below is a US number and a converted one is not
  # comparable. A foreign range still prints, with its currency on it.
  defp pay_bonus(%{"min" => min} = salary) when is_number(min) do
    cond do
      salary["currency"] not in [nil, "USD"] -> 0.0
      interval_of(salary) != "year" -> 0.0
      min >= 180_000 -> 1.0
      min >= 140_000 -> 0.5
      true -> 0.0
    end
  end

  defp pay_bonus(_), do: 0.0

  @doc """
  The pay interval as one of `"year"`, `"hour"` or `nil`.

  Three fetchers spell it three ways — the Greenhouse prose scan yields "year",
  Ashby's structured component "1 year", Lever "per-year-salary" — and a rank
  that recognised one spelling read the other two as "no pay stated", which is
  the same number zero for a different reason.
  """
  def interval_of(%{"interval" => interval}) when is_binary(interval) do
    normalized = interval |> String.downcase() |> String.replace(~r/[^a-z]/, "")

    cond do
      String.contains?(normalized, "year") -> "year"
      String.contains?(normalized, "hour") -> "hour"
      true -> nil
    end
  end

  def interval_of(_), do: nil

  defp fit_phrase(listing) do
    case listing["fit_score"] do
      nil -> nil
      score when is_float(score) -> "fit #{Float.round(score, 1)}"
      score -> "fit #{score}"
    end
  end

  defp pay_phrase(%{"min" => min, "max" => max} = salary)
       when is_number(min) and is_number(max) do
    range = "#{money(salary["currency"], min)}–#{money(salary["currency"], max)}"

    case interval_of(salary) do
      "hour" -> range <> "/hr"
      "year" -> range
      # A number with no period is not an annual salary. Saying so beats both
      # silence and a wrong suffix.
      nil -> range <> " (period not stated)"
    end
  end

  defp pay_phrase(_), do: "no comp posted"

  # A CAD or EUR range stated in dollars is a number the candidate would have to
  # convert before trusting it, so the currency travels with the amount.
  defp money(currency, amount) when currency in [nil, "USD"], do: "$#{compact(amount)}"
  defp money(currency, amount), do: "#{currency} #{compact(amount)}"

  defp place_phrase(listing) do
    case place(listing["location"]) do
      :colorado -> "Colorado"
      :remote -> "remote"
      :unknown -> "location not captured"
      :elsewhere -> location_name(listing["location"])
    end
  end

  defp abroad?(haystack) do
    Regex.match?(@abroad, haystack) and not Regex.match?(@home, haystack)
  end

  defp location_name(%{"name" => name}) when is_binary(name) and name != "", do: name
  defp location_name(_), do: nil

  defp location_names(location) do
    primary =
      case location["name"] do
        name when is_binary(name) -> [name]
        _ -> []
      end

    secondary =
      case location["secondary"] do
        list when is_list(list) -> Enum.filter(list, &is_binary/1)
        _ -> []
      end

    primary ++ secondary
  end

  # "$220K" reads better in an inbox line than "$220000".
  defp compact(nil), do: "?"
  defp compact(amount) when amount >= 1_000, do: "#{round(amount / 1_000)}K"
  defp compact(amount), do: to_string(amount)

  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)
  defp clamp_limit(_), do: @default_limit
end
