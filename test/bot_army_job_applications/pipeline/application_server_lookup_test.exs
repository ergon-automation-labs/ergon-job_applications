defmodule BotArmyJobApplications.ApplicationServerLookupTest do
  @moduledoc """
  A missing ApplicationServer is not a missing application.

  `ApplicationSupervisor.init/1` starts one server per non-terminal row and gives
  up if the Repo is not ready — on a cold boot it usually is not, and then every
  pre-existing application had no server, so artifact generation answered
  `not_found` for a row `job.application.list` had just returned. These tests pin
  the two properties of the on-demand path: it never raises on the way to
  `not_found`, and every public door goes through it.
  """
  use ExUnit.Case, async: false

  alias BotArmyJobApplications.ApplicationServer

  test "a malformed id is not found, not a crash" do
    # `Repo.get/2` raises on an id the column cannot cast. A request from a
    # surface must be able to name a bad id and get an answer.
    assert ApplicationServer.get("not-a-uuid") == {:error, :not_found}
    assert ApplicationServer.transition("not-a-uuid", "applied") == {:error, :not_found}
    assert ApplicationServer.set_artifacts("not-a-uuid", %{}) == {:error, :not_found}
  end

  test "an application the database does not have is not found, not a crash" do
    assert ApplicationServer.get(Ecto.UUID.generate()) == {:error, :not_found}
  end
end
