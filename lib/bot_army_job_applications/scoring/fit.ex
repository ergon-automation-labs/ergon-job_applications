defmodule BotArmyJobApplications.Scoring.Fit do
  @moduledoc """
  How well one listing matches the resume, 0–10, deterministically.

  This is the radar's own ranking. Before it, "worth looking at" was a number a
  different bot produced for a different corpus (RSS items through an LLM pain
  sieve in `bot_army_rss_polling`), so a Greenhouse posting could never be
  ranked and a 2498-row feed had no order at all.

  Three components, each with a stated maximum, so the score can be explained
  by the reasons it carries:

    * role family in the title — 0, 3 or 5
    * distinct resume skills named in the text — 1 each, maximum 4
    * seniority — 0 or 1

  Penalties subtract, because an internship, an unpaid role or a clearance
  requirement is a *different job*, not a weak match:

    * "intern" / "internship" / "new grad" / "entry level" — 5
    * "unpaid" — 5
    * "security clearance" / "ts/sci" / "top secret" — 3

  A listing is scored **only with a profile**. No profile means no number: the
  caller stores `nil`, and `nil` is the honest answer. A zero would say "we
  looked and you do not fit", which is a different claim and a false one.
  """

  alias BotArmyJobApplications.Scoring.Profile

  @threshold 7

  @max_skills 4
  @max_text_chars 20_000

  # Below this the listing is not the job the resume describes.
  @below_seniority_penalty 0
  @above_seniority_penalty 0

  @doc """
  The score at which a listing is "worth looking at". Seven is the number the
  ingest path already treats as high signal, so the radar keeps one threshold
  instead of two that drift apart.
  """
  def threshold, do: @threshold

  @doc """
  Score one listing against one resume profile.

  Returns `{:ok, %{score: 0..10, reasons: [String.t()]}}`. The reasons are the
  receipt: every point in the number is visible in a string a human can read.
  """
  @spec score(map(), Profile.t()) :: {:ok, %{score: non_neg_integer(), reasons: [String.t()]}}
  def score(listing, %Profile{} = profile) when is_map(listing) do
    title = title_of(listing)
    text = comparison_text(listing, title)

    {families, family_points} = family_points(profile, title)
    {skills, skill_points} = skill_points(profile, text)
    {seniority_points, seniority_reason} = seniority_points(title, profile.seniority)
    {penalty, penalty_reasons} = penalties(title, text)

    total = max(0, min(10, family_points + skill_points + seniority_points - penalty))

    reasons =
      []
      |> maybe_reason(families != [], "role: #{Enum.join(families, ", ")}")
      |> maybe_reason(skills != [], "skills: #{Enum.join(skills, ", ")}")
      |> maybe_reason(seniority_reason != nil, seniority_reason)
      |> Kernel.++(penalty_reasons)

    {:ok, %{score: total, reasons: reasons}}
  end

  @doc """
  The text a listing is matched against: title, tags, and the body.

  Truncated because a 200 KB job description is a scrape artefact, not a job,
  and matching 60 patterns against the whole of it 2500 times is a cost with no
  additional signal.
  """
  def comparison_text(listing, title) when is_map(listing) do
    [title, tags_text(listing["jd_tags"]), listing["jd_text"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
    |> String.slice(0, @max_text_chars)
    |> String.downcase()
  end

  defp title_of(listing) do
    case listing["role_title"] || listing["title"] do
      title when is_binary(title) -> title
      _ -> ""
    end
  end

  defp tags_text(tags) when is_list(tags) do
    tags
    |> Enum.map(fn
      tag when is_binary(tag) -> tag
      tag when is_map(tag) -> Map.get(tag, "name", "") |> to_string()
      _ -> ""
    end)
    |> Enum.join(" ")
  end

  defp tags_text(tags) when is_map(tags) do
    tags |> Map.values() |> Enum.map(&to_string/1) |> Enum.join(" ")
  end

  defp tags_text(_), do: ""

  defp family_points(profile, title) do
    families =
      title
      |> Profile.families_in()
      |> Enum.filter(&(&1 in profile.families))

    points =
      case length(families) do
        0 -> 0
        1 -> 3
        _ -> 5
      end

    {families, points}
  end

  defp skill_points(profile, text) do
    matched =
      for {skill, regex} <- profile.patterns,
          Regex.match?(regex, text),
          do: skill

    {Enum.take(matched, 8), min(@max_skills, length(matched))}
  end

  defp seniority_points(title, resume_level) do
    listing_level = listing_seniority(title)
    distance = listing_level - resume_level

    cond do
      distance < -1 ->
        {below_seniority_points(),
         "seniority: #{name(listing_level)} is below #{name(resume_level)}"}

      distance > 1 ->
        {above_seniority_points(),
         "seniority: #{name(listing_level)} is above #{name(resume_level)}"}

      true ->
        {1, "seniority: #{name(listing_level)} matches #{name(resume_level)}"}
    end
  end

  defp below_seniority_points, do: @below_seniority_penalty
  defp above_seniority_points, do: @above_seniority_penalty

  # Intern 0, junior 1, mid 2, senior 3, staff 4, principal 5, executive 6.
  # A title with no level word is mid: a posting that does not say "senior" is
  # not asking for one, and guessing upward would inflate every listing.
  defp listing_seniority(title) do
    down = String.downcase(title)

    cond do
      Regex.match?(~r/\b(intern|internship)\b/, down) -> 0
      Regex.match?(~r/\b(junior|jr|entry[- ]level|new grad|graduate)\b/, down) -> 1
      Regex.match?(~r/\b(director|vp|vice president|head of|chief)\b/, down) -> 6
      Regex.match?(~r/\bprincipal\b/, down) -> 5
      Regex.match?(~r/\bstaff\b/, down) -> 4
      Regex.match?(~r/\b(lead|senior|sr)\b/, down) -> 3
      true -> 2
    end
  end

  defp name(0), do: "intern"
  defp name(1), do: "junior"
  defp name(2), do: "mid"
  defp name(3), do: "senior"
  defp name(4), do: "staff"
  defp name(5), do: "principal"
  defp name(_), do: "executive"

  defp penalties(title, text) do
    [
      {5,
       Regex.match?(~r/\b(intern|internship|new grad|entry[- ]level)\b/, String.downcase(title)),
       "penalty: internship-level role"},
      {5, Regex.match?(~r/\bunpaid\b/, text), "penalty: unpaid role"},
      {3, Regex.match?(~r/\b(security clearance|ts\/sci|top secret|secret clearance)\b/, text),
       "penalty: clearance required"}
    ]
    |> Enum.filter(fn {_points, hit?, _reason} -> hit? end)
    |> then(fn hits -> {Enum.sum(Enum.map(hits, &elem(&1, 0))), Enum.map(hits, &elem(&1, 2))} end)
  end

  defp maybe_reason(reasons, true, reason), do: reasons ++ [reason]
  defp maybe_reason(reasons, _false, _reason), do: reasons
end
