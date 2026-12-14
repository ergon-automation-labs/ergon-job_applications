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
  A `gtd.inbox.add` envelope for one shortlisted listing.

  GTD's inbox door requires `raw_text`; it validates that field before it does
  anything else, so an event carrying `item` instead is logged as invalid and
  the listing never reaches the inbox.
  """
  @spec inbox_event(map(), String.t(), String.t()) :: map()
  def inbox_event(listing, tenant_id, user_id) when is_map(listing) do
    %{
      "event" => "gtd.inbox.add",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => node() |> Atom.to_string(),
      "triggered_by" => "job_applications.shortlist",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "user_id" => user_id,
      "payload" => %{
        "raw_text" => item_text(listing),
        "source" => "job_shortlist",
        "source_metadata" => %{
          "listing_id" => listing["id"],
          "company" => listing["company"],
          "role" => listing["role_title"],
          "fit_score" => listing["fit_score"],
          "salary_range" => listing["salary_range"],
          "location" => listing["location"],
          "jd_url" => listing["jd_url"]
        }
      }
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
      remote or String.contains?(haystack, @remote_terms) -> :remote
      true -> :elsewhere
    end
  end

  def place(_), do: :unknown

  defp eligible?(listing, min_fit, opts) do
    fit = listing["fit_score"]

    is_map(listing) and
      is_number(fit) and
      fit >= min_fit and
      (Keyword.get(opts, :force, false) or listing["gtd_pushed"] != true) and
      (Keyword.get(opts, :include_anywhere, false) or place(listing["location"]) != :elsewhere)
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

  defp pay_bonus(%{"interval" => "year", "min" => min}) when is_number(min) do
    cond do
      min >= 180_000 -> 1.0
      min >= 140_000 -> 0.5
      true -> 0.0
    end
  end

  defp pay_bonus(_), do: 0.0

  defp fit_phrase(listing) do
    case listing["fit_score"] do
      nil -> nil
      score when is_float(score) -> "fit #{Float.round(score, 1)}"
      score -> "fit #{score}"
    end
  end

  defp pay_phrase(%{"interval" => "year"} = salary) do
    "$#{compact(salary["min"])}–$#{compact(salary["max"])}"
  end

  defp pay_phrase(%{"interval" => "hour"} = salary) do
    "$#{compact(salary["min"])}–$#{compact(salary["max"])}/hr"
  end

  defp pay_phrase(_), do: "no comp posted"

  defp place_phrase(listing) do
    case place(listing["location"]) do
      :colorado -> "Colorado"
      :remote -> "remote"
      :unknown -> "location not captured"
      :elsewhere -> location_name(listing["location"])
    end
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
