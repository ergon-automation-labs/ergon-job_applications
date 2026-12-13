defmodule BotArmyJobApplications.ApplicationSchemaTest do
  @moduledoc """
  `applications.tenant_id` is NOT NULL and `validate_required` names it, but the
  changeset's cast list did not — so the field was dropped before validation and
  every create from the surface failed with `tenant_id: can't be blank` while the
  handler was sending a perfectly good tenant.
  """
  use ExUnit.Case, async: true

  alias BotArmyJobApplications.Schemas.Application

  @tenant_id "00000000-0000-0000-0000-000000000001"
  @user_id "00000000-0000-0000-0000-000000000002"

  defp attrs do
    %{
      "tenant_id" => @tenant_id,
      "user_id" => @user_id,
      "company" => "Anthropic",
      "role_title" => "Staff Engineer",
      "state" => "identified"
    }
  end

  test "a create with tenant and user is valid" do
    changeset = Application.changeset(%Application{}, attrs())

    assert changeset.valid?, inspect(changeset.errors)
    assert Ecto.Changeset.get_field(changeset, :tenant_id) == @tenant_id
    assert Ecto.Changeset.get_field(changeset, :user_id) == @user_id
  end

  test "a create without a tenant is refused, rather than written blank" do
    changeset = Application.changeset(%Application{}, Map.delete(attrs(), "tenant_id"))

    refute changeset.valid?
    assert {"can't be blank", _} = changeset.errors[:tenant_id]
  end

  test "the user id is optional — the operator default is applied by the caller" do
    changeset = Application.changeset(%Application{}, Map.delete(attrs(), "user_id"))

    assert changeset.valid?, inspect(changeset.errors)
  end
end
