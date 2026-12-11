defmodule BotArmyJobApplications.ListingFieldsTest do
  @moduledoc """
  The radar was dead in the store, not in the translator.

  `sieve_score` was built by the ingest handler and dropped by the insert map;
  `paradigm_translation` was written by `ListingStore.update/3` and dropped,
  then the store re-read the row and handed back a map without it. Four lists
  had to agree and nothing asserted that they did.

  These tests are the assertion: one carried list, and a schema field that is
  not on it fails here instead of disappearing at runtime.
  """
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.ListingStore
  alias BotArmyJobApplications.Schemas.Listing

  # Ecto owns these: `id` is generated, timestamps are set by the adapter, and
  # `to_map/1` publishes them under their wire names.
  @adapter_fields [:id, :inserted_at, :updated_at]

  defp schema_fields do
    Listing.__schema__(:fields) -- @adapter_fields
  end

  test "every schema field is carried by the store" do
    missing = schema_fields() -- ListingStore.carried_fields()

    assert missing == [],
           "these fields exist on the schema but the store drops them: #{inspect(missing)}"
  end

  test "the store carries no field the schema does not have" do
    extra = ListingStore.carried_fields() -- Listing.__schema__(:fields)

    assert extra == [],
           "the store persists fields that are not on the schema: #{inspect(extra)}"
  end

  test "payload_attrs keeps the radar fields the ingest handler produces" do
    payload = %{
      "company" => "Acme",
      "role_title" => "Platform Engineer",
      "sieve_score" => 8,
      "paradigm_translation" => %{
        "detected_pain" => "manual deployment",
        "paradigm_match" => "agentic orchestration",
        "attack_plan" => "ship the loop, not the tool"
      },
      "synthesized_at" => ~N[2026-12-11 19:00:00]
    }

    attrs = ListingStore.payload_attrs(payload)

    assert attrs["sieve_score"] == 8
    assert attrs["paradigm_translation"]["attack_plan"] == "ship the loop, not the tool"
    assert attrs["synthesized_at"] == ~N[2026-12-11 19:00:00]
  end

  test "payload_attrs prefers the payload and falls back to the defaults" do
    defaults = %{status: "new", company: "from-row", sieve_score: 3}

    attrs = ListingStore.payload_attrs(%{"company" => "from-payload"}, defaults)

    assert attrs["company"] == "from-payload"
    assert attrs["status"] == "new"
    assert attrs["sieve_score"] == 3
  end

  test "the changeset accepts what the payload carries" do
    changeset =
      Listing.changeset(%Listing{}, %{
        "tenant_id" => "00000000-0000-0000-0000-000000000001",
        "company" => "Acme",
        "role_title" => "Platform Engineer",
        "sieve_score" => 9,
        "paradigm_translation" => %{"attack_plan" => "ship the loop"},
        "synthesized_at" => ~N[2026-12-11 19:00:00]
      })

    assert changeset.valid?

    # The reason `listings` was empty: `tenant_id` is NOT NULL and
    # `validate_required/2` asks for it, but the cast list did not include it,
    # so the ingest path's insert could only ever fail.
    assert changeset.changes.tenant_id == "00000000-0000-0000-0000-000000000001"

    changed = Ecto.Changeset.apply_changes(changeset)

    assert changed.sieve_score == 9
    assert changed.paradigm_translation == %{"attack_plan" => "ship the loop"}
    assert changed.synthesized_at == ~N[2026-12-11 19:00:00]
  end

  test "to_map publishes the radar fields under their wire names" do
    listing = %Listing{
      id: "11111111-1111-1111-1111-111111111111",
      tenant_id: "00000000-0000-0000-0000-000000000001",
      user_id: nil,
      company: "Acme",
      role_title: "Platform Engineer",
      sieve_score: 8,
      paradigm_translation: %{"attack_plan" => "ship the loop"},
      synthesized_at: ~N[2026-12-11 19:00:00],
      inserted_at: ~N[2026-12-11 18:00:00],
      updated_at: ~N[2026-12-11 18:30:00]
    }

    map = ListingStore.to_map(listing)

    assert map["id"] == "11111111-1111-1111-1111-111111111111"
    assert map["tenant_id"] == "00000000-0000-0000-0000-000000000001"
    assert map["user_id"] == nil
    assert map["sieve_score"] == 8
    assert map["paradigm_translation"] == %{"attack_plan" => "ship the loop"}
    assert map["synthesized_at"] == "2026-12-11T19:00:00Z"
    assert map["created_at"] == "2026-12-11T18:00:00Z"
    assert map["updated_at"] == "2026-12-11T18:30:00Z"
    assert is_nil(map["discovered_at"])
  end

  test "an update cannot move a listing to another tenant or user" do
    refute :tenant_id in ListingStore.updatable_fields()
    refute :user_id in ListingStore.updatable_fields()

    attrs =
      ListingStore.payload_attrs(
        %{"tenant_id" => "22222222-2222-2222-2222-222222222222", "sieve_score" => 5},
        %{tenant_id: "00000000-0000-0000-0000-000000000001"},
        ListingStore.updatable_fields()
      )

    refute Map.has_key?(attrs, "tenant_id")
    assert attrs["sieve_score"] == 5
  end
end
