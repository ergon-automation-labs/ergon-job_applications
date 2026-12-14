defmodule BotArmyJobApplications.Ingestion.Backfill do
  @moduledoc """
  Fill `location` and `salary_range` on listings that landed before those fields
  were captured.

  3,570 Greenhouse listings were ingested on 2026-12-11, when
  `IngestHandler.build_listing_attrs/4` had no `location` in its whitelist. They
  cannot be repaired by re-ingesting: the dedup hash makes every one of them a
  duplicate, so the ingest path answers `{:ok, :duplicate}` and writes nothing.

  This door reads the same fetchers the ingest worker reads, matches each payload
  to the stored row by the same dedup hash, and fills only the fields that are
  empty. A backfill must never overwrite a number someone else measured — an
  empty `salary_range` is a gap, a present one is an answer.

  `backfill/1` is pure with respect to the network only where a fetcher is
  injected, which is how the tests exercise the matching and the fill rule
  without a board.
  """

  require Logger

  alias BotArmyJobApplications.Ingestion.{AshbyFetcher, Dedup, GreenhouseFetcher, LeverFetcher}

  @fields ["location", "salary_range"]

  @doc """
  Backfill every board configured for this node.

  Options:

    * `:sources` — which fetchers to consult, default all three
    * `:dry_run` — count what would change without writing
    * `:tenant_id` — the tenant whose rows are repaired
    * `:fetcher` — `fn board -> {:ok, payloads} | {:error, reason} end`, for tests
  """
  def backfill(opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id) || default_tenant()
    sources = Keyword.get(opts, :sources, ["greenhouse", "lever", "ashby"])
    dry_run = Keyword.get(opts, :dry_run, false)
    fetch = Keyword.get(opts, :fetcher, &fetch_board/1)

    boards = boards() |> Enum.filter(&(&1.source in sources))

    totals =
      Enum.reduce(boards, %{boards: 0, seen: 0, filled: 0, skipped: 0}, fn board, acc ->
        case fetch.(board) do
          {:ok, payloads} ->
            counted =
              Enum.reduce(payloads, acc, fn payload, inner ->
                fill(payload, tenant_id, dry_run, inner)
              end)

            Map.update!(counted, :boards, &(&1 + 1))

          {:error, reason} ->
            Logger.warning(
              "Backfill could not read #{board.source}/#{board.id}: #{inspect(reason)}"
            )

            acc
        end
      end)

    Logger.info(
      "Backfill #{if dry_run, do: "(dry run) ", else: ""}" <>
        "#{totals.boards} board(s), #{totals.seen} listing(s) seen, " <>
        "#{totals.filled} filled, #{totals.skipped} already complete"
    )

    {:ok, totals}
  end

  defp fill(payload, tenant_id, dry_run, acc) do
    acc = Map.update!(acc, :seen, &(&1 + 1))

    with {:ok, listing} <- find(payload, tenant_id),
         attrs when map_size(attrs) > 0 <- attrs_to_fill(listing, payload) do
      unless dry_run do
        case listing_store().update(tenant_id, listing["id"], attrs) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("Backfill update failed for #{listing["id"]}: #{inspect(reason)}")
        end
      end

      Map.update!(acc, :filled, &(&1 + 1))
    else
      _ -> Map.update!(acc, :skipped, &(&1 + 1))
    end
  end

  defp find(payload, tenant_id) do
    hash = Dedup.dedup_hash(payload["company"], payload["role_title"], payload["jd_url"])
    listing_store().get_by_dedup_hash(tenant_id, hash)
  end

  @doc """
  The fields to write: empty here, present in the payload.

  Public and pure so the rule is assertable without a store: a field that is
  already set is an answer and stays; a field the fetch did not produce is not
  evidence of anything and stays empty.
  """
  def attrs_to_fill(listing, payload) when is_map(listing) and is_map(payload) do
    Enum.reduce(@fields, %{}, fn field, acc ->
      case {listing[field], payload[field]} do
        {empty, value} when empty in [nil, %{}] and not is_nil(value) and value != %{} ->
          Map.put(acc, field, value)

        _ ->
          acc
      end
    end)
  end

  def attrs_to_fill(_listing, _payload), do: %{}

  defp boards do
    Application.get_env(:bot_army_job_applications, :ingestion_boards, [])
    |> Enum.map(&normalize/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize(board) when is_map(board) do
    # Pillar config arrives with string keys from JSON and atom keys from an
    # application env written in Elixir. One reader, so a board cannot be
    # visible to the worker and invisible to the backfill.
    config = Map.new(board, fn {key, value} -> {to_string(key), value} end)
    id = config["board_token"] || config["site"] || config["org"]

    case config["source"] do
      source when source in ["greenhouse", "lever", "ashby"] and is_binary(id) ->
        %{source: source, id: id, company: config["company_name"] || id}

      _ ->
        nil
    end
  end

  defp normalize(_), do: nil

  defp fetch_board(%{source: "greenhouse", id: token, company: company}),
    do: GreenhouseFetcher.fetch_jobs(token, company_name: company)

  defp fetch_board(%{source: "lever", id: site, company: company}),
    do: LeverFetcher.fetch_jobs(site, company_name: company)

  defp fetch_board(%{source: "ashby", id: org, company: company}),
    do: AshbyFetcher.fetch_jobs(org, company_name: company)

  defp listing_store do
    Application.get_env(
      :bot_army_job_applications,
      :listing_store,
      BotArmyJobApplications.ListingStore
    )
  end

  defp default_tenant do
    Application.get_env(
      :bot_army_job_applications,
      :default_tenant_id,
      "00000000-0000-0000-0000-000000000001"
    )
  end
end
