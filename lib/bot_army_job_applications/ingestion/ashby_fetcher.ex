defmodule BotArmyJobApplications.Ingestion.AshbyFetcher do
  @moduledoc """
  Fetches job listings from an Ashby job board.

  API: GET https://api.ashbyhq.com/posting-api/job-board/{org}?includeCompensation=true
  No auth required. `org` is the slug in `https://jobs.ashbyhq.com/{org}`.

  Ashby is where most of the current AI-infrastructure companies hire, and none
  of them are reachable through Greenhouse: Modal, Sierra, Poolside and most of
  the 2024+ cohort live here. The radar was reading eleven Greenhouse boards,
  which made "no listings match" indistinguishable from "this company is not on
  Greenhouse at all".

  Two fields the Greenhouse board API does not give are present here:
  `workplaceType`/`isRemote` (so a Denver candidate can tell remote from New
  York onsite) and a structured `compensation` object (so pay is read, not
  guessed from prose).
  """

  require Logger

  @base_url "https://api.ashbyhq.com/posting-api/job-board"

  @doc """
  Fetch every listed posting on an Ashby board.

  Returns `{:ok, [%{...}]}` payloads ready for `job.listings.ingest`, or
  `{:error, reason}`. `:board_not_found` is its own reason: a wrong slug and a
  network failure call for different operator responses.
  """
  def fetch_jobs(org, opts \\ []) when is_binary(org) do
    company_name = Keyword.get(opts, :company_name, org)
    url = "#{@base_url}/#{URI.encode(org)}?includeCompensation=true"

    case Req.get(url, receive_timeout: 30_000) do
      {:ok, %{status: 200, body: %{"jobs" => jobs}}} when is_list(jobs) ->
        listed = Enum.filter(jobs, &listed?/1)
        {:ok, Enum.map(listed, &to_listing_payload(&1, org, company_name))}

      {:ok, %{status: 200}} ->
        {:error, :unexpected_shape}

      {:ok, %{status: 404}} ->
        {:error, :board_not_found}

      {:ok, %{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "One Ashby posting as an ingest payload."
  def to_listing_payload(job, org, company_name) when is_map(job) do
    %{
      "source" => "ashby",
      "source_url" => "https://jobs.ashbyhq.com/#{org}",
      "company" => company_name,
      "role_title" => job["title"] || "Unknown",
      "jd_url" => job["jobUrl"] || job["applyUrl"],
      "jd_text" => job["descriptionPlain"] || "",
      "location" => location(job),
      "salary_range" =>
        BotArmyJobApplications.Ingestion.Salary.from_compensation(job["compensation"]),
      "discovered_at" => NaiveDateTime.utc_now() |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
    }
  end

  # An unlisted posting is a draft the company has taken off its board; ingesting
  # it would put a role in the radar that nobody can apply to.
  defp listed?(job), do: Map.get(job, "isListed", true) != false

  defp location(job) do
    name = job["location"]
    secondary = secondary_locations(job)

    if is_binary(name) or secondary != [] do
      %{
        "name" => name,
        "kind" => job["workplaceType"],
        "remote" => job["isRemote"] == true,
        "secondary" => secondary
      }
    end
  end

  defp secondary_locations(job) do
    job
    |> Map.get("secondaryLocations", [])
    |> case do
      list when is_list(list) -> Enum.map(list, & &1["location"]) |> Enum.reject(&is_nil/1)
      _ -> []
    end
  end
end
