defmodule BotArmyJobApplications.Schemas.Listing do
  @moduledoc """
  Ecto schema for job listings.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @foreign_key_type Ecto.UUID

  schema "listings" do
    field(:source, :string)
    field(:source_url, :string)
    field(:company, :string)
    field(:role_title, :string)
    field(:jd_text, :string)
    field(:jd_url, :string)
    field(:jd_tags, :map)
    field(:salary_range, :map)
    field(:location, :map)
    field(:coverage_score, :float)
    field(:status, :string)
    field(:discovered_at, :naive_datetime)
    field(:scored_at, :naive_datetime)
    field(:dedup_hash, :string)
    field(:recommendation_score, :float)
    field(:recommendation_reason, :string)
    field(:gtd_pushed, :boolean, default: false)

    # The radar's own three fields. `sieve_score` is how strongly the listing's
    # text matched the problem-marker library (nil = never sieved);
    # `paradigm_translation` is the pain -> pattern -> attack-plan answer;
    # `synthesized_at` is when it was produced, so a stale translation can be
    # told from a fresh one. They were produced before this schema had them,
    # which is why the translation never reached a reader.
    field(:sieve_score, :integer)
    field(:paradigm_translation, :map)
    field(:synthesized_at, :naive_datetime)

    # The radar's own ranking: how well the listing matches the resumes in
    # PARA (`BotArmyJobApplications.Scoring.Fit`). `fit_score` is nil when no
    # resume was readable — unmeasured, not zero — and `fit_reasons` says which
    # parts of the resume matched, so a number on a screen can be argued with.
    field(:fit_score, :integer)
    field(:fit_reasons, {:array, :string}, default: [])

    field(:tenant_id, :binary_id)
    field(:user_id, :binary_id)
    timestamps()
  end

  @doc false
  def changeset(listing, attrs) do
    listing
    |> cast(attrs, [
      # `tenant_id` is required by the table (NOT NULL) and by
      # `validate_required/2` below, but it was not in this list — so every
      # insert from the ingest path failed validation and returned
      # `{:error, :database_error}`. A column that the changeset refuses to cast
      # is not a column the bot can write.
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
    ])
    |> validate_required([:company, :role_title, :tenant_id])
  end
end
