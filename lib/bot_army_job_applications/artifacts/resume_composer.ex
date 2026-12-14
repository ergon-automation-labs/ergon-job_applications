defmodule BotArmyJobApplications.ResumeComposer do
  @moduledoc """
  Pure Elixir resume composition engine.

  Analyzes a resume against job description tags and produces:
  - Scored and filtered resume bullets
  - Selected summary variant
  - Filtered skills
  - Coverage score (matched_tags / total_jd_tags)

  No LLM calls, fully deterministic and testable.
  """

  @doc """
  Compose a resume for a given job description.

  Takes a resume (with roles, bullets, and skills) and JD tags.
  Returns composed resume with scoring and filtering applied.

  ## Returns
  ```elixir
  %{
    roles: [%{title, company, bullets: [scored_bullets]}],
    summary: selected_summary_variant,
    skills: filtered_skills,
    coverage_score: float (0.0-1.0)
  }
  ```
  """
  def compose(resume, jd_tags) when is_map(resume) and is_list(jd_tags) do
    # 1. Find dominant tag in JD
    dominant_tag = find_dominant_tag(jd_tags)

    # 2. Score and filter bullets, selecting alt phrasings
    roles = compose_roles(resume["roles"] || [], jd_tags, dominant_tag)

    # 3. Select summary variant
    summary = select_summary_variant(resume, dominant_tag)

    # 4. Filter and score skills
    skills = filter_and_score_skills(resume["skills"] || [], jd_tags)

    # 5. Calculate coverage score
    matched_tags = count_matched_tags(roles, skills, jd_tags)
    coverage_score = if Enum.empty?(jd_tags), do: 0.0, else: matched_tags / length(jd_tags)

    identity = resume["identity"] || %{}

    %{
      "roles" => roles,
      "summary" => summary,
      "skills" => skills,
      "name" => identity["name"] || "",
      "contact" => identity["contact"] || %{},
      "education" => identity["education"] || [],
      "earlier_roles" => identity["earlier_roles"] || [],
      "skills_section" => fill_skills(skills, resume["skills"] || []),
      "coverage_score" => coverage_score,
      "matched_tags_count" => matched_tags,
      "total_tags_count" => length(jd_tags)
    }
  end

  @doc """
  Calculate tag overlap score between two tag lists.

  Uses dot product / Jaccard similarity.
  """
  def calculate_tag_overlap(tags1, tags2) when is_list(tags1) and is_list(tags2) do
    intersection = MapSet.intersection(MapSet.new(tags1), MapSet.new(tags2))
    MapSet.size(intersection)
  end

  # Private helpers

  defp find_dominant_tag(jd_tags) do
    if Enum.empty?(jd_tags), do: nil, else: List.first(jd_tags)
  end

  defp compose_roles(roles, jd_tags, _dominant_tag) do
    Enum.map(roles, fn role ->
      bullets = role["bullets"] || []

      composed_bullets =
        Enum.map(bullets, fn bullet ->
          score = bullet_relevance(bullet, jd_tags)
          selected_phrasing = select_best_phrasing(bullet, jd_tags)

          %{
            "original_text" => bullet["text"],
            "selected_text" => selected_phrasing,
            "tag_score" => score,
            "tags" => bullet["tags"] || [],
            "strength" => bullet["strength"] || "medium"
          }
        end)
        |> Enum.sort_by(&Map.get(&1, "tag_score"), :desc)

      Map.put(role, "bullets", composed_bullets)
    end)
  end

  defp select_best_phrasing(bullet, jd_tags) do
    alt_phrasings = bullet["alt_phrasings"] || []

    if Enum.empty?(alt_phrasings) do
      bullet["text"]
    else
      alt_phrasings
      |> Enum.map(fn phrasing ->
        # Count word overlap with JD text/tags
        overlap_score = count_word_overlap(phrasing, jd_tags)
        {phrasing, overlap_score}
      end)
      |> Enum.max_by(fn {_, score} -> score end)
      |> elem(0)
    end
  end

  defp count_word_overlap(phrasing, jd_tags) when is_binary(phrasing) do
    phrasing_words = phrasing |> String.downcase() |> String.split()
    tag_words = jd_tags |> Enum.flat_map(&String.split/1)

    phrasing_words
    |> Enum.count(fn word -> Enum.any?(tag_words, &String.contains?(&1, word)) end)
  end

  defp select_summary_variant(resume, dominant_tag) do
    identity = resume["identity"] || %{}
    summary_variants = identity["summary_variants"] || %{}

    if dominant_tag && Map.has_key?(summary_variants, dominant_tag) do
      summary_variants[dominant_tag]
    else
      identity["summary"] || ""
    end
  end

  @skills_floor 8

  defp filter_and_score_skills(skills, jd_tags) do
    for skill <- skills,
        relevance = skill_relevance(skill, jd_tags),
        relevance > 0 do
      Map.merge(skill, %{
        "relevance_score" => relevance,
        "proficiency" => skill["proficiency"] || "proficient"
      })
    end
    |> Enum.sort_by(& &1["relevance_score"], :desc)
  end

  # The filter keeps only the skills that *name* a posting tag, which is right for
  # ordering and coverage and wrong as a document: a 26-technology resume scored
  # against a posting whose tags are mostly languages it does not claim produced
  # "## Skills\nAWS, Kubernetes" — two words where the source listed a stack.
  #
  # `skills` stays the matched set, because coverage counts it. `skills_section`
  # is what a reader sees: matching skills lead, then the rest of the stack fills
  # to a readable floor. Two keys because they answer two different questions.
  defp fill_skills(selected, all_skills) do
    if length(selected) >= @skills_floor do
      selected
    else
      selected_names = MapSet.new(Enum.map(selected, &skill_name/1))

      rest =
        all_skills
        |> Enum.reject(&MapSet.member?(selected_names, skill_name(&1)))
        |> Enum.map(&Map.put(&1, "relevance_score", 0))
        |> Enum.take(@skills_floor - length(selected))

      selected ++ rest
    end
  end

  defp skill_name(%{"name" => name}) when is_binary(name), do: name
  defp skill_name(name) when is_binary(name), do: name
  defp skill_name(_), do: ""

  defp count_matched_tags(roles, skills, jd_tags) do
    candidates =
      Enum.flat_map(roles, fn role ->
        Enum.flat_map(role["bullets"] || [], fn bullet ->
          (bullet["tags"] || []) ++
            [bullet["original_text"] || bullet["selected_text"] || bullet["text"] || ""]
        end)
      end) ++
        Enum.flat_map(skills, fn skill ->
          (skill["tags"] || []) ++ [skill["name"] || ""]
        end)

    Enum.count(jd_tags, &named_by?(&1, candidates))
  end

  # A resume imported from the vault has no `tags` on its bullets or skills —
  # nothing ever writes that column — so scoring on tags alone gave every bullet
  # zero, kept the database order, dropped every skill from the variant, and
  # reported coverage 0.0 for a resume that names Kubernetes eleven times. Read
  # the text that is actually there.
  defp bullet_relevance(bullet, jd_tags) do
    candidates = (bullet["tags"] || []) ++ [bullet["text"] || ""]
    Enum.count(jd_tags, &named_by?(&1, candidates))
  end

  defp skill_relevance(skill, jd_tags) do
    candidates = (skill["tags"] || []) ++ [skill["name"] || ""]
    Enum.count(jd_tags, &named_by?(&1, candidates))
  end

  defp named_by?(tag, candidates) when is_binary(tag) do
    needle = normalize_tag(tag)
    needle != "" and Enum.any?(candidates, &names?(&1, needle))
  end

  defp named_by?(_tag, _candidates), do: false

  # Word boundaries, because "Go" inside "Google" is not the Go tag: a substring
  # test would report every resume as covering every short tag it happens to
  # contain.
  defp names?(candidate, needle) when is_binary(candidate) do
    haystack = normalize_tag(candidate)

    haystack == needle or
      (String.length(needle) >= 3 and
         Regex.match?(~r/(^|[^a-z0-9])#{Regex.escape(needle)}([^a-z0-9]|$)/u, haystack))
  end

  defp names?(_candidate, _needle), do: false

  defp normalize_tag(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[ \t\x{00a0}]+/u, " ")
    |> String.trim()
  end

  defp normalize_tag(_), do: ""
end
