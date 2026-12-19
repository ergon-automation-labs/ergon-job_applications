defmodule BotArmyJobApplications.Scoring.Profile do
  @moduledoc """
  A resume, reduced to the things a job listing can be compared against.

  The radar had no ranking of its own. `sieve_score` is a judgement about the
  *problem* a listing describes, produced by an LLM in `bot_army_rss_polling`,
  and board-sourced listings never pass through it — so all 2498 ingested rows
  had `sieve_score IS NULL` and the feed had no order. This is the other half:
  the resume, parsed once, so a listing can be measured against it
  deterministically, with no model call and no per-listing cost.

  Three things are deliberately **not** in here:

    * **Location.** The resume does not state a search area, so scoring it would
      mean inventing a preference and calling it a measurement. A listing's
      location is reported by the UI; it is not part of the fit score.
    * **Years of experience.** `2019 – 2026` turned into a number and compared to
      "5+ years required" measures how the posting was written, not whether she
      fits.
    * **Anything about money.** Salary is negotiation, not fit.

  Everything is derived from the markdown, so editing the resume changes the
  score with no code change: refetch, reparse, rescore.
  """

  @typedoc """
  `families` are canonical role families the resume plausibly covers,
  `patterns` are precompiled matchers for `skills` (compiled once at parse time
  so scoring 2500 listings does not recompile 2500 times).
  """
  @type t :: %__MODULE__{
          sources: [String.t()],
          families: [String.t()],
          skills: [String.t()],
          patterns: [{String.t(), Regex.t()}],
          seniority: 0..5
        }

  defstruct sources: [], families: [], skills: [], patterns: [], seniority: 2

  # Role families, each with the phrases that put a title in it. Two families in
  # one title ("staff platform/reliability engineer") is a better fit than one,
  # which is why `Fit` pays 5 for two and 3 for one.
  @role_families %{
    "site reliability" => ["site reliability", "sre", "reliability engineer"],
    "platform" => ["platform engineer", "platform engineering"],
    "infrastructure" => ["infrastructure"],
    "devops" => ["devops", "dev ops"],
    "systems" => ["systems engineer", "systems engineering"],
    "cloud" => ["cloud engineer", "cloud platform", "cloud infrastructure"],
    "agentic" => [
      "agentic",
      "ai infrastructure",
      "llm infrastructure",
      "ai platform",
      "agent infrastructure",
      "ai engineer"
    ],
    "distributed" => ["distributed systems"],
    "backend" => ["backend engineer", "back end engineer", "backend"],
    "data" => ["data engineer", "data platform", "data infrastructure"],
    "security" => ["security engineer", "application security", "appsec"],
    "developer experience" => [
      "developer experience",
      "developer productivity",
      "developer tooling",
      "developer platform",
      "engineering enablement",
      "ai enablement",
      "devex"
    ],
    "observability" => ["observability"],
    "forward deployed" => [
      "forward deployed",
      "forward-deployed",
      "solutions engineer",
      "customer engineer"
    ]
  }

  # Tokens that appear in nearly every posting. Matching them would put every
  # listing a point closer to the top and tell the reader nothing.
  @ambiguous ~w(go r c ai ml ts js ui ux api)

  @skill_min_length 2

  @seniority_words %{
    "principal" => 5,
    "staff" => 4,
    "lead" => 3,
    "senior" => 3,
    "sr" => 3
  }

  @doc """
  Parse one resume markdown document.

  `source` is kept so a score can say which resume produced it.
  """
  @spec from_markdown(String.t(), String.t() | nil) :: {:ok, t()} | {:error, term()}
  def from_markdown(markdown, source \\ nil) when is_binary(markdown) do
    from_markdowns([{source || "resume", markdown}])
  end

  @doc """
  Parse several resumes and return their union.

  A person has more than one resume — a general one, an agentic-AI one, a
  forward-deployed one — and a listing that matches *any* of them matches her.
  Merging is the union, never the intersection: an intersection would score a
  listing zero for not naming every framing at once.
  """
  @spec from_markdowns([{String.t(), String.t()}]) :: {:ok, t()} | {:error, term()}
  def from_markdowns(docs) when is_list(docs) do
    parsed =
      docs
      |> Enum.filter(fn {_source, markdown} ->
        is_binary(markdown) and String.trim(markdown) != ""
      end)
      |> Enum.map(fn {source, markdown} ->
        %{
          source: source,
          skills: table_skills(markdown),
          families: family_names(markdown),
          seniority: seniority_of(markdown)
        }
      end)

    case parsed do
      [] ->
        {:error, :no_readable_resume}

      _ ->
        skills = parsed |> Enum.flat_map(& &1.skills) |> Enum.uniq() |> Enum.sort()

        {:ok,
         %__MODULE__{
           sources: Enum.map(parsed, & &1.source),
           skills: skills,
           patterns: compile_patterns(skills),
           families: parsed |> Enum.flat_map(& &1.families) |> Enum.uniq() |> Enum.sort(),
           seniority: parsed |> Enum.map(& &1.seniority) |> Enum.max()
         }}
    end
  end

  @doc "Canonical role families the resume covers."
  def role_families, do: @role_families

  @doc """
  The family names a title belongs to. Public so a test can assert the mapping
  without going through a whole score.
  """
  @spec families_in(String.t()) :: [String.t()]
  def families_in(title) when is_binary(title) do
    down = String.downcase(title)

    for {family, phrases} <- @role_families,
        Enum.any?(phrases, &String.contains?(down, &1)),
        do: family
  end

  @doc """
  The resume's seniority as a number: 0 intern, 1 junior, 2 mid, 3 senior,
  4 staff, 5 principal. Mid when the resume names no level, because a resume
  with no level word is not asserting one.
  """
  @spec seniority_of(String.t()) :: 0..5
  def seniority_of(markdown) when is_binary(markdown) do
    down = String.downcase(markdown)

    found =
      for {word, level} <- @seniority_words,
          Regex.match?(~r/\b#{word}\b/, down),
          do: level

    case found do
      [] -> 2
      levels -> Enum.max(levels)
    end
  end

  defp family_names(markdown) do
    families_in(markdown)
  end

  # The skills table is the resume's own machine-readable section:
  #   | **Cloud & Infra** | AWS (EKS, ECS, S3), Terraform, SaltStack |
  # Anything not in a table row is prose, and parsing prose for skills finds
  # "responsible", "experience" and "team".
  defp table_skills(markdown) do
    markdown
    |> String.split("\n")
    |> Enum.flat_map(&row_skills/1)
    |> Enum.uniq()
  end

  defp row_skills(line) do
    case Regex.run(~r/^\|\s*(.+?)\s*\|\s*(.+?)\s*\|\s*$/, line) do
      [_, category, cell] ->
        if header_row?(category, cell), do: [], else: split_skills(cell)

      _ ->
        []
    end
  end

  defp header_row?(category, cell) do
    String.downcase(String.replace(category, "*", "")) == "category" or
      String.match?(cell, ~r/^[-:\s]+$/)
  end

  defp split_skills(cell) do
    cell
    |> String.replace("*", "")
    |> split_outside_parens()
    |> Enum.map(&normalize_skill/1)
    |> Enum.reject(&(&1 == ""))
  end

  # "AWS (EKS, ECS, S3)" is one skill group, not three skills: splitting on every
  # comma turned it into "aws (eks", "ecs", "s3)" — one truncated skill and two
  # fragments that match nothing.
  defp split_outside_parens(text) do
    {parts, current, _depth} =
      text
      |> String.graphemes()
      |> Enum.reduce({[], "", 0}, fn
        "(", {parts, current, depth} ->
          {parts, current <> "(", depth + 1}

        ")", {parts, current, depth} ->
          {parts, current <> ")", max(depth - 1, 0)}

        ",", {parts, current, 0} ->
          {[current | parts], "", 0}

        char, {parts, current, depth} ->
          {parts, current <> char, depth}
      end)

    Enum.reverse([current | parts])
  end

  defp normalize_skill(raw) do
    raw
    |> String.replace(~r/\([^)]*\)/, "")
    |> String.trim()
    |> String.downcase()
  rescue
    _ -> ""
  end

  defp compile_patterns(skills) do
    for skill <- skills,
        String.length(skill) >= @skill_min_length,
        skill not in @ambiguous,
        skill =~ ~r/[a-z]/,
        {:ok, regex} <- [compile(skill)],
        do: {skill, regex}
  end

  defp compile(skill) do
    # No lookbehind: a leading boundary is expressed as a consumed group so this
    # works on every :re build. The trailing lookahead keeps "go" out of "go-to",
    # and the leading group keeps "aws" out of "laws".
    Regex.compile("(?:^|[^a-z0-9])#{Regex.escape(skill)}(?![a-z0-9])", "i")
  end
end
