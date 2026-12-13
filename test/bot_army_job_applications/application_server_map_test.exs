defmodule BotArmyJobApplications.ApplicationServerMapTest do
  @moduledoc """
  The application server's state map is the only thing it knows, and
  `set_artifacts/2` hands `state["tenant_id"]` straight to the store.

  The map omitted `tenant_id` and `user_id`, so the artifact write asked the
  store for `update(nil, id, …)` — a FunctionClauseError in the store, which
  killed the calling supervisor and took the NATS consumer down with `(stop)`
  mid-cover-letter. The page then waited for a reply that could no longer arrive.

  So the assertion is completeness: every column the schema has must be on the
  map the server publishes.
  """
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.ApplicationServer
  alias BotArmyJobApplications.Schemas.Application

  @tenant_id "00000000-0000-0000-0000-000000000001"
  @user_id "00000000-0000-0000-0000-000000000002"

  # Ecto owns these, and the map renames the timestamps for the wire.
  @wire_names %{
    inserted_at: "created_at",
    updated_at: "updated_at"
  }

  defp application do
    %Application{
      id: Ecto.UUID.generate(),
      tenant_id: Ecto.UUID.cast!(@tenant_id),
      user_id: Ecto.UUID.cast!(@user_id),
      company: "Tailscale",
      role_title: "Head of Communications",
      state: "identified",
      inserted_at: ~N[2026-12-13 11:09:08],
      updated_at: ~N[2026-12-13 11:09:30]
    }
  end

  test "the map carries the tenant and the operator" do
    map = ApplicationServer.schema_to_map(application())

    assert map["tenant_id"] == @tenant_id
    assert map["user_id"] == @user_id
  end

  test "the map carries every column the schema has" do
    map = ApplicationServer.schema_to_map(application())

    missing =
      Enum.reject(Application.__schema__(:fields), fn field ->
        Map.has_key?(map, Map.get(@wire_names, field, Atom.to_string(field)))
      end)

    assert missing == [],
           "these columns never reach the server's state map: #{inspect(missing)}"
  end
end
