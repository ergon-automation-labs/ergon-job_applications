defmodule BotArmyJobApplications.Ranking do
  @moduledoc """
  Job application ranking and scoring algorithm.

  Ranks applications by composite score considering:
  - Fit (the radar's 0-10 posting-vs-profile score): 40%
  - State priority (actionable now): 30%
  - Salary range alignment: 20%
  - Role seniority match: 10%

  ## Why fit and not coverage

  Coverage scores how completely the *generated resume* names the posting's
  extracted keyword list, out of ~39 tags a model pulled from prose. A resume
  that names "Kubernetes" eleven times still scores low, because the tag list
  contains phrases no resume states verbatim ("10+ Years Experience", "NCCL").
  Its distribution sits far below the other components, so mixing it in made work
  look like a regression: on 0.2.140 four applications with no artifacts scored
  0.62 while the one whose resume had been written for the job scored 0.54.
  Coverage answers "is my artifact complete", which is not "which application
  should I work on next".

  Fit answers the latter, on the same arithmetic that ranks the radar, so a
  number called fit means one thing across both pages.

  A component the application has not been measured on is **excluded and the
  rest renormalised**, not defaulted to the midpoint: unknown is not better than
  measured.

  ## Usage

      applications = ApplicationStore.list()
      ranked = Ranking.rank(applications)
      # => [
      #   {application, 0.92},
      #   {application, 0.87},
      #   {application, 0.73}
      # ]

      top_5 = Ranking.top_n(applications, 5)
      # => [{app, score}, ...]

      score = Ranking.score(application)
      # => 0.87
  """

  @type application :: map()
  @type score :: float()
  @type ranked :: [{application(), score()}]

  # State priority weights (what stages are most actionable)
  @state_priorities %{
    "ready_to_submit" => 1.0,
    "drafting" => 0.95,
    "identified" => 0.90,
    "submitted" => 0.70,
    "phone_screen" => 0.60,
    "technical" => 0.50,
    "offer" => 0.40,
    "accepted" => 0.30,
    "declined" => 0.0,
    "rejected" => 0.0,
    "ghosted" => 0.0
  }

  # Weights for scoring factors
  @weights %{
    fit: 0.40,
    state_priority: 0.30,
    salary_alignment: 0.20,
    role_match: 0.10
  }

  @doc """
  Calculate a single application's rank score (0-1).
  """
  @spec score(application()) :: score()
  def score(application) when is_map(application) do
    components = [
      {@weights.fit, score_fit(application)},
      {@weights.state_priority, score_state(application)},
      {@weights.salary_alignment, score_salary(application)},
      {@weights.role_match, score_role(application)}
    ]

    weighted(components)
  end

  # A `nil` value means "not measured", and it takes its weight with it. With
  # nothing measured there is no score to report, and 0.0 is the honest answer:
  # it sorts an unmeasured application after every measured one instead of above
  # the ones that were scored low.
  defp weighted(components) do
    measured = Enum.reject(components, fn {_weight, value} -> is_nil(value) end)
    total_weight = Enum.reduce(measured, 0.0, fn {weight, _}, sum -> sum + weight end)

    case total_weight do
      0.0 ->
        0.0

      total ->
        measured
        |> Enum.reduce(0.0, fn {weight, value}, sum -> sum + weight * value end)
        |> Kernel./(total)
    end
  end

  @doc """
  Rank all applications by composite score (highest first).
  """
  @spec rank(list(application())) :: ranked()
  def rank(applications) when is_list(applications) do
    applications
    |> Enum.map(fn app ->
      {app, score(app)}
    end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
  end

  @doc """
  Return top N ranked applications.
  """
  @spec top_n(list(application()), non_neg_integer()) :: ranked()
  def top_n(applications, n) when is_list(applications) and is_integer(n) and n >= 0 do
    applications
    |> rank()
    |> Enum.take(n)
  end

  @doc """
  Group applications by ranking tier.

  Returns `{high, medium, low}` tuple with applications grouped by score.
  Tiers: high >= 0.75, medium >= 0.50, low < 0.50
  """
  @spec by_tier(list(application())) :: {ranked(), ranked(), ranked()}
  def by_tier(applications) when is_list(applications) do
    ranked = rank(applications)

    {
      Enum.filter(ranked, fn {_, s} -> s >= 0.75 end),
      Enum.filter(ranked, fn {_, s} -> s >= 0.50 and s < 0.75 end),
      Enum.filter(ranked, fn {_, s} -> s < 0.50 end)
    }
  end

  # ============================================================================
  # Scoring Functions
  # ============================================================================

  # The radar's 0-10 fit, as 0-1. `nil` when the posting has not been scored
  # against the resume profile yet (no profile, or `make radar-rescore` owed).
  defp score_fit(application) do
    case Map.get(application, "fit_score") do
      score when is_number(score) -> score |> min(10) |> max(0) |> Kernel./(10)
      _ -> nil
    end
  end

  # State priority: which pipeline stage is most actionable now
  defp score_state(application) do
    state = Map.get(application, "state", "identified")
    Map.get(@state_priorities, state, 0.5)
  end

  # Salary alignment: is compensation acceptable? `nil` when the posting names no
  # range — an unstated salary is not a middling salary.
  defp score_salary(application) do
    case Map.get(application, "salary_range") do
      nil -> nil
      range when is_map(range) and map_size(range) > 0 -> score_salary_range(range)
      _ -> nil
    end
  end

  defp score_salary_range(range) do
    min_salary = Map.get(range, "min")
    max_salary = Map.get(range, "max")
    score_salary_bounds(min_salary, max_salary)
  end

  defp score_salary_bounds(nil, nil), do: nil

  defp score_salary_bounds(min, nil) when is_number(min),
    do: if(min >= 100_000, do: 1.0, else: 0.7)

  defp score_salary_bounds(nil, max) when is_number(max),
    do: if(max >= 150_000, do: 1.0, else: 0.6)

  defp score_salary_bounds(min, max) when is_number(min) and is_number(max) do
    cond do
      min >= 150_000 and max >= 200_000 -> 1.0
      min >= 120_000 and max >= 150_000 -> 0.9
      min >= 100_000 and max >= 120_000 -> 0.7
      min >= 80_000 and max >= 100_000 -> 0.5
      true -> 0.3
    end
  end

  defp score_salary_bounds(_, _), do: 0.5

  # Role seniority match: does the role fit experience level?
  #
  # `jd_tags` is a list of strings on every application the artifact pipeline has
  # scored — the composer and the JD analysis both write a list. This function
  # only understood the older `%{"seniority" => ...}` map, so a real application
  # fell through to the neutral 0.5 and the 10% component was a constant. Read the
  # shapes that are actually written: a list of tags, and the title as a fallback.
  defp score_role(application) do
    tags = Map.get(application, "jd_tags")
    title = Map.get(application, "role_title") || Map.get(application, "title") || ""

    case tags do
      map when is_map(map) and map_size(map) > 0 -> score_role_from_tags(map)
      list when is_list(list) and list != [] -> score_role_from_tag_list(list)
      _ -> score_role_from_title(title)
    end
  end

  defp score_role_from_tag_list(tags) do
    strings = Enum.filter(tags, &is_binary/1)

    seniority =
      case Enum.find_value(strings, &seniority_word(String.downcase(&1))) do
        nil -> 0.5
        word -> score_seniority(%{"seniority" => word})
      end

    # How targeted the posting is, out of the tags the model extracted.
    specificity =
      cond do
        length(strings) >= 12 -> 1.0
        length(strings) >= 8 -> 0.9
        length(strings) >= 4 -> 0.7
        length(strings) >= 1 -> 0.5
        true -> 0.3
      end

    (seniority + specificity) / 2
  end

  defp seniority_word(text) do
    cond do
      text =~ ~r/\b(staff|principal|lead)\b/ -> "staff"
      text =~ ~r/\bsenior\b/ -> "senior"
      text =~ ~r/\b(junior|entry)\b/ -> "junior"
      true -> nil
    end
  end

  defp score_role_from_title(title) when is_binary(title) do
    case seniority_word(String.downcase(title)) do
      nil -> 0.5
      word -> score_seniority(%{"seniority" => word})
    end
  end

  defp score_role_from_title(_), do: 0.5

  defp score_role_from_tags(tags) do
    # Score based on tags like seniority, tech specificity, etc.
    seniority_score = score_seniority(tags)
    specificity_score = score_specificity(tags)

    (seniority_score + specificity_score) / 2
  end

  # Higher seniority = higher score (looking for role matches)
  defp score_seniority(tags) do
    case Map.get(tags, "seniority") do
      "senior" -> 0.9
      "mid" -> 0.8
      "junior" -> 0.6
      "entry" -> 0.5
      "lead" -> 0.95
      "staff" -> 0.95
      _ -> 0.5
    end
  end

  # Specific tech stacks = higher score (more targeted role)
  defp score_specificity(tags) do
    tech_count =
      case Map.get(tags, "technologies", []) do
        list when is_list(list) -> length(list)
        _ -> 0
      end

    frameworks =
      case Map.get(tags, "frameworks", []) do
        list when is_list(list) -> length(list)
        _ -> 0
      end

    total_specificity = tech_count + frameworks

    cond do
      total_specificity >= 8 -> 1.0
      total_specificity >= 5 -> 0.9
      total_specificity >= 3 -> 0.7
      total_specificity >= 1 -> 0.5
      true -> 0.3
    end
  end
end
