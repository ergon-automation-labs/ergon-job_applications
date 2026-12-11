defmodule BotArmyJobApplications.ListingStore do
  @moduledoc """
  Listing storage GenServer.

  Maintains an in-memory cache of job listings loaded from the database.
  Provides CRUD operations that update both cache and persistence layer.
  """

  use GenServer
  require Logger

  import Ecto.Query, only: [from: 2, limit: 2, order_by: 2]

  @server __MODULE__

  # One list, four uses. Before this, a field had to be added in four places
  # (the insert map, the update map, `to_map`, and the schema's cast
  # list) and the compiler said nothing when one was missed — which is exactly
  # how `sieve_score` and `paradigm_translation` were produced and dropped.
  # `test/bot_army_job_applications/listing_fields_test.exs` fails if a schema
  # field is not carried here, so the next field cannot be half-added.
  @carried_fields [
    :tenant_id,
    :user_id,
    :source,
    :source_url,
    :company,
    :role_title,
    :jd_text,
    :jd_url,
    :jd_tags,
    :salary_range,
    :location,
    :coverage_score,
    :status,
    :discovered_at,
    :scored_at,
    :dedup_hash,
    :recommendation_score,
    :recommendation_reason,
    :gtd_pushed,
    :sieve_score,
    :paradigm_translation,
    :synthesized_at,
    :fit_score,
    :fit_reasons
  ]

  # An update may rewrite what a listing says, never who owns it: a payload
  # that carries a different tenant_id must not be able to move the row.
  @updatable_fields @carried_fields -- [:tenant_id, :user_id]

  @doc "Every listing field this store persists and hands back."
  def carried_fields, do: @carried_fields

  @doc "The subset an update may change."
  def updatable_fields, do: @updatable_fields

  @doc """
  Builds changeset attributes from a payload, filling absent keys from
  `defaults` (a map keyed by the schema's atoms).
  """
  def payload_attrs(payload, defaults \\ %{}, fields \\ @carried_fields) do
    Map.new(fields, fn field ->
      key = Atom.to_string(field)
      {key, Map.get(payload, key, Map.get(defaults, field))}
    end)
  end

  @doc """
  The JSON map a caller sees. Timestamps are ISO-8601 strings and the UUIDs are
  strings, because this map is a wire shape, not a struct.
  """
  def to_map(%BotArmyJobApplications.Schemas.Listing{} = listing) do
    Enum.reduce(@carried_fields, %{"id" => to_string(listing.id)}, fn field, acc ->
      Map.put(acc, Atom.to_string(field), format_field(field, Map.get(listing, field)))
    end)
    |> Map.merge(%{
      "created_at" => iso(listing.inserted_at),
      "updated_at" => iso(listing.updated_at)
    })
  end

  defp format_field(:tenant_id, value), do: to_string(value)
  defp format_field(:user_id, nil), do: nil
  defp format_field(:user_id, value), do: to_string(value)
  defp format_field(:synthesized_at, nil), do: nil
  defp format_field(:synthesized_at, value), do: iso(value)
  # A NULL `fit_reasons` is "never scored", and the wire shape should say that
  # with an empty list rather than a null the UI has to special-case.
  defp format_field(:fit_reasons, nil), do: []
  defp format_field(:discovered_at, nil), do: nil
  defp format_field(:discovered_at, value), do: iso(value)
  defp format_field(:scored_at, nil), do: nil
  defp format_field(:scored_at, value), do: iso(value)
  defp format_field(_field, value), do: value

  defp iso(nil), do: nil
  defp iso(value), do: BotArmyLibraryRuntime.Timestamp.utc_iso8601(value)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: @server)
  end

  def create(payload) when is_map(payload) do
    GenServer.call(@server, {:create, payload})
  end

  def update(tenant_id, listing_id, payload)
      when is_binary(tenant_id) and is_binary(listing_id) and is_map(payload) do
    GenServer.call(@server, {:update, tenant_id, listing_id, payload})
  end

  def get(tenant_id, listing_id) when is_binary(tenant_id) and is_binary(listing_id) do
    GenServer.call(@server, {:get, tenant_id, listing_id})
  end

  def get_by_dedup_hash(tenant_id, dedup_hash)
      when is_binary(tenant_id) and is_binary(dedup_hash) do
    GenServer.call(@server, {:get_by_dedup_hash, tenant_id, dedup_hash})
  end

  def list(tenant_id, opts \\ []) when is_binary(tenant_id) do
    GenServer.call(@server, {:list, tenant_id, opts})
  end

  def clear do
    GenServer.call(@server, :clear)
  end

  @doc """
  Score one page of listings against the resume profile.

  This lives in the store because the store owns the cache. A rescore that
  wrote through `Repo` directly would leave `job.listings.list` serving the old
  numbers until the next restart — the same shape as the bug where
  `paradigm_translation` was written and then read back without it.

  Returns `%{scored: n, remaining: m}` so a caller can page until `remaining`
  is zero without loading 2500 rows into one reply.
  """
  def rescore_chunk(profile, limit \\ 200, force \\ false) do
    GenServer.call(@server, {:rescore_chunk, profile, limit, force}, 120_000)
  end

  @impl true
  def init(_opts) do
    Logger.info("ListingStore started")

    state =
      try do
        listings = BotArmyJobApplications.Repo.all(BotArmyJobApplications.Schemas.Listing)
        loaded_count = length(listings)
        Logger.info("ListingStore loaded #{loaded_count} listings from database")

        Enum.reduce(listings, %{}, fn listing, acc ->
          Map.put(acc, listing.id |> to_string(), to_map(listing))
        end)
      rescue
        e ->
          Logger.warning(
            "Could not load listings from database. Starting with empty state. Error: #{inspect(e)}"
          )

          %{}
      end

    {:ok, state}
  end

  @impl true
  def handle_call({:create, payload}, _from, state) do
    listing_id = Ecto.UUID.generate()

    changeset =
      BotArmyJobApplications.Schemas.Listing.changeset(
        %BotArmyJobApplications.Schemas.Listing{id: listing_id},
        payload_attrs(payload, %{status: "new", gtd_pushed: false})
      )

    case BotArmyJobApplications.Repo.insert(changeset) do
      {:ok, db_listing} ->
        listing = to_map(db_listing)
        new_state = Map.put(state, listing_id, listing)
        Logger.info("Created listing in database: #{listing_id}")
        {:reply, {:ok, listing}, new_state}

      {:error, changeset} ->
        Logger.error("Failed to create listing: #{inspect(changeset.errors)}")
        {:reply, {:error, :database_error}, state}
    end
  end

  @impl true
  def handle_call({:update, tenant_id, listing_id, payload}, _from, state) do
    case Map.get(state, listing_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      listing ->
        if listing["tenant_id"] != tenant_id do
          {:reply, {:error, :not_found}, state}
        else
          listing_uuid = Ecto.UUID.cast!(listing_id)

          db_listing =
            BotArmyJobApplications.Repo.get(BotArmyJobApplications.Schemas.Listing, listing_uuid)

          if db_listing do
            changeset =
              BotArmyJobApplications.Schemas.Listing.changeset(
                db_listing,
                payload_attrs(payload, listing_defaults(db_listing), @updatable_fields)
              )

            case BotArmyJobApplications.Repo.update(changeset) do
              {:ok, updated_db_listing} ->
                updated_listing = to_map(updated_db_listing)
                new_state = Map.put(state, listing_id, updated_listing)
                Logger.info("Updated listing in database: #{listing_id}")
                {:reply, {:ok, updated_listing}, new_state}

              {:error, changeset} ->
                Logger.error("Failed to update listing: #{inspect(changeset.errors)}")
                {:reply, {:error, :database_error}, state}
            end
          else
            {:reply, {:error, :not_found}, state}
          end
        end
    end
  end

  @impl true
  def handle_call({:get, tenant_id, listing_id}, _from, state) do
    case Map.get(state, listing_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      listing ->
        if listing["tenant_id"] == tenant_id do
          {:reply, {:ok, listing}, state}
        else
          {:reply, {:error, :not_found}, state}
        end
    end
  end

  @impl true
  def handle_call({:get_by_dedup_hash, tenant_id, dedup_hash}, _from, state) do
    result =
      case BotArmyJobApplications.Repo.get_by(BotArmyJobApplications.Schemas.Listing,
             dedup_hash: dedup_hash
           ) do
        nil ->
          {:error, :not_found}

        listing ->
          if to_map(listing)["tenant_id"] == tenant_id do
            {:ok, to_map(listing)}
          else
            {:error, :not_found}
          end
      end

    {:reply, result, state}
  end

  @impl true
  def handle_call({:list, tenant_id, opts}, _from, state) do
    listings =
      state
      |> Map.values()
      |> Enum.filter(&(&1["tenant_id"] == tenant_id))

    # Apply filters if provided
    filtered =
      case Keyword.get(opts, :status) do
        nil -> listings
        status -> Enum.filter(listings, &(&1["status"] == status))
      end

    {:reply, {:ok, filtered}, state}
  end

  @impl true
  def handle_call({:rescore_chunk, profile, limit, force}, _from, state) do
    query =
      if force do
        from(l in BotArmyJobApplications.Schemas.Listing, select: l)
      else
        from(l in BotArmyJobApplications.Schemas.Listing, where: is_nil(l.fit_score), select: l)
      end

    rows =
      query
      |> limit(^limit)
      |> order_by(asc: :inserted_at)
      |> BotArmyJobApplications.Repo.all()

    {state, scored} =
      Enum.reduce(rows, {state, 0}, fn row, {acc, count} ->
        case BotArmyJobApplications.Scoring.Fit.score(to_map(row), profile) do
          {:ok, %{score: score, reasons: reasons}} ->
            case BotArmyJobApplications.Repo.update(
                   BotArmyJobApplications.Schemas.Listing.changeset(row, %{
                     "fit_score" => score,
                     "fit_reasons" => reasons
                   })
                 ) do
              {:ok, updated} ->
                {Map.put(acc, to_string(updated.id), to_map(updated)), count + 1}

              {:error, changeset} ->
                Logger.error("Rescore failed for #{row.id}: #{inspect(changeset.errors)}")
                {acc, count}
            end

          {:error, reason} ->
            Logger.error("Rescore has no profile: #{inspect(reason)}")
            {acc, count}
        end
      end)

    remaining =
      BotArmyJobApplications.Repo.aggregate(
        from(l in BotArmyJobApplications.Schemas.Listing, where: is_nil(l.fit_score)),
        :count
      )

    {:reply, {:ok, %{scored: scored, remaining: remaining}}, state}
  end

  @impl true
  def handle_call(:clear, _from, _state) do
    Logger.debug("Clearing all listings from database and state")
    BotArmyJobApplications.Repo.delete_all(BotArmyJobApplications.Schemas.Listing)
    {:reply, :ok, %{}}
  end

  @doc """
  The defaults an update starts from: the row as it is now, keyed by schema
  field. `__meta__` is Ecto bookkeeping, not a field.
  """
  def listing_defaults(%BotArmyJobApplications.Schemas.Listing{} = listing) do
    listing
    |> Map.from_struct()
    |> Map.drop([:__meta__])
  end
end
