defmodule BotArmyJobApplications.Ingestion.Worker do
  @moduledoc """
  Periodically fetches job listings from configured Greenhouse, Lever and Ashby
  boards, publishes each to job.listings.ingest for dedup and storage.

  A source with no clause here fails silently in the only way that matters: the
  board is configured, the tick runs, and no listing is ever published. That is
  why every new source gets a `normalize_board/1` clause and a `fetch_board/1`
  clause in the same change.
  """

  use GenServer
  require Logger

  # 6 hours
  @default_interval_ms 6 * 60 * 60 * 1000

  # A period of six hours measured from boot means the first fetch happens six
  # hours after every restart — and every deploy restarts the bot, so a bot that
  # is deployed more often than the interval never fetches at all. That is not
  # hypothetical: mini logged `started with 0 board(s)` from 2026-04 until the
  # pillar was fixed, and once boards arrived the timer still had to elapse.
  # Fetch once, shortly after boot, then on the interval.
  @boot_delay_ms 30_000

  # `run_fetch_all/1` ran inline in the GenServer callback: twelve HTTP fetches,
  # each with its own `receive_timeout`, and one board that never answers holds
  # the process forever — no completion log, no further ticks, and health stays
  # green because the process is idle, not busy. Measured on mini 2026-12-11:
  # 2498 listings landed and `Ingestion fetch done` never printed.
  @fetch_budget_ms 300_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Trigger a fetch run now (e.g. from NATS job.listings.fetch.request).
  """
  def run_fetch do
    GenServer.cast(__MODULE__, :fetch)
  end

  @impl true
  def init(opts) do
    interval_ms =
      Keyword.get(opts, :interval_ms) ||
        Application.get_env(
          :bot_army_job_applications,
          :ingestion_interval_ms,
          @default_interval_ms
        )

    boards = get_boards()

    case first_tick_delay_ms(interval_ms, length(boards)) do
      nil -> :ok
      delay -> Process.send_after(self(), :tick, delay)
    end

    Logger.info(
      "IngestionWorker started with #{length(boards)} board(s), interval=#{interval_ms}ms"
    )

    {:ok, %{interval_ms: interval_ms, boards: boards}}
  end

  @doc """
  When to run the first fetch after boot, or `nil` for never.

  `nil` when the worker is disabled (`interval_ms <= 0`) or there is nothing to
  fetch: a zero-board worker that logs a fetch every six hours is noise.
  """
  def first_tick_delay_ms(interval_ms, board_count) do
    cond do
      interval_ms <= 0 -> nil
      board_count > 0 -> min(@boot_delay_ms, interval_ms)
      true -> nil
    end
  end

  @doc "How long one whole fetch run may take before it is killed."
  def fetch_budget_ms, do: @fetch_budget_ms

  @impl true
  def handle_cast(:fetch, state) do
    fetch_with_budget(state.boards, state.interval_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info(:tick, state) do
    fetch_with_budget(state.boards, state.interval_ms)

    if state.interval_ms > 0 do
      Process.send_after(self(), :tick, state.interval_ms)
    end

    {:noreply, state}
  end

  # Progress is a cycle that finished inside the budget. A budget kill, a crash, or no boards
  # at all is not progress, so `make stuck-check` marks the worker STUCK after two intervals
  # of them. A cycle where every board errored still counts: the fetch ran to its end.
  @doc false
  def fetch_with_budget(
        boards,
        interval_ms,
        run \\ &run_fetch_all/1,
        budget_ms \\ @fetch_budget_ms
      )

  def fetch_with_budget([], _interval_ms, _run, _budget_ms) do
    Logger.info("Ingestion fetch skipped: no boards configured")
    []
  end

  def fetch_with_budget(boards, interval_ms, run, budget_ms) do
    task = Task.async(fn -> run.(boards) end)

    case Task.yield(task, budget_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, results} ->
        record_cycle(interval_ms)
        results

      {:exit, reason} ->
        Logger.warning(
          "Ingestion fetch crashed after #{length(boards)} board(s): #{inspect(reason)}"
        )

        []

      nil ->
        Logger.warning(
          "Ingestion fetch exceeded #{div(budget_ms, 1000)}s and was killed " <>
            "(#{length(boards)} board(s) attempted); the worker stays responsive and retries on the next tick"
        )

        []
    end
  end

  defp record_cycle(interval_ms) when interval_ms > 0 do
    BotArmyLibraryRuntime.Progress.touch(:ingestion, cadence_seconds: div(interval_ms, 1000))
  end

  defp record_cycle(_interval_ms), do: BotArmyLibraryRuntime.Progress.touch(:ingestion)

  defp run_fetch_all(boards) do
    Logger.info("Ingestion fetch starting for #{length(boards)} board(s)")

    results =
      Enum.map(boards, fn board ->
        fetch_board(board)
      end)

    created = results |> List.flatten() |> length()

    Logger.info(
      "Ingestion fetch done: #{length(boards)} boards, #{created} listing(s) published for ingest"
    )

    results
  end

  defp fetch_board(%{source: "greenhouse", board_token: token} = board) do
    company = Map.get(board, :company_name, token)

    case BotArmyJobApplications.Ingestion.GreenhouseFetcher.fetch_jobs(token,
           company_name: company
         ) do
      {:ok, listings} ->
        Enum.each(listings, &BotArmyJobApplications.NATS.Publisher.publish_listing_ingest/1)
        Logger.info("Greenhouse board #{token}: #{length(listings)} listing(s)")
        listings

      {:error, reason} ->
        Logger.warning("Greenhouse fetch failed for #{token}: #{inspect(reason)}")
        []
    end
  end

  defp fetch_board(%{source: "lever", site: site} = board) do
    company = Map.get(board, :company_name, site)

    case BotArmyJobApplications.Ingestion.LeverFetcher.fetch_jobs(site, company_name: company) do
      {:ok, listings} ->
        Enum.each(listings, &BotArmyJobApplications.NATS.Publisher.publish_listing_ingest/1)
        Logger.info("Lever board #{site}: #{length(listings)} listing(s)")
        listings

      {:error, reason} ->
        Logger.warning("Lever fetch failed for #{site}: #{inspect(reason)}")
        []
    end
  end

  defp fetch_board(%{source: "ashby", board_token: org} = board) do
    company = Map.get(board, :company_name, org)

    case BotArmyJobApplications.Ingestion.AshbyFetcher.fetch_jobs(org, company_name: company) do
      {:ok, listings} ->
        Enum.each(listings, &BotArmyJobApplications.NATS.Publisher.publish_listing_ingest/1)
        Logger.info("Ashby board #{org}: #{length(listings)} listing(s)")
        listings

      {:error, :board_not_found} ->
        Logger.warning("Ashby board #{org}: no such board (wrong org slug?)")
        []

      {:error, reason} ->
        Logger.warning("Ashby fetch failed for #{org}: #{inspect(reason)}")
        []
    end
  end

  defp fetch_board(other) do
    Logger.warning("Unknown board config: #{inspect(other)}")
    []
  end

  defp get_boards do
    Application.get_env(:bot_army_job_applications, :ingestion_boards, [])
    |> Enum.map(&normalize_board/1)
  end

  defp normalize_board(%{source: _} = b), do: b

  defp normalize_board(%{"source" => "greenhouse", "board_token" => token} = b) do
    %{source: "greenhouse", board_token: token, company_name: b["company_name"] || token}
  end

  defp normalize_board(%{"source" => "lever", "site" => site} = b) do
    %{source: "lever", site: site, company_name: b["company_name"] || site}
  end

  defp normalize_board(%{"source" => "ashby", "board_token" => org} = b) do
    %{source: "ashby", board_token: org, company_name: b["company_name"] || org}
  end

  # An Ashby board's slug is the org in jobs.ashbyhq.com/<org>. Accept `site`
  # too, because that is the key a Lever board uses and an operator adding a
  # board by hand will reach for the word they saw last.
  defp normalize_board(%{"source" => "ashby", "site" => org} = b) do
    %{source: "ashby", board_token: org, company_name: b["company_name"] || org}
  end

  defp normalize_board(b), do: b
end
