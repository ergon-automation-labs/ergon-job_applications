defmodule ApplicationCreateTenantTest do
  @moduledoc """
  `applications.tenant_id` is NOT NULL and `ApplicationStore.create/1` casts it
  straight from the payload. `ApplicationHandler.handle_create/1` resolved the
  tenant from the envelope and then dropped it on the floor, so every create —
  from the surface, from the TUI, from `mix job_applications.apply_from_listing`
  — failed validation with `tenant_id: can't be blank`. Measured on mini
  2026-12-13: the log said exactly that for a well-formed envelope.

  These tests stand where the store stands and read the payload it is handed,
  which is the only place the bug is visible: validation passes, the store
  refuses, and both the caller and the page see "nothing happened".
  """
  use ExUnit.Case, async: false
  @moduletag :handlers

  import Mox

  alias BotArmyJobApplications.Handlers.ApplicationHandler

  setup :verify_on_exit!

  setup do
    previous = Application.get_env(:bot_army_job_applications, :application_supervisor)

    Application.put_env(
      :bot_army_job_applications,
      :application_supervisor,
      __MODULE__.SupervisorStub
    )

    on_exit(fn ->
      if previous do
        Application.put_env(:bot_army_job_applications, :application_supervisor, previous)
      else
        Application.delete_env(:bot_army_job_applications, :application_supervisor)
      end
    end)

    :ok
  end

  defmodule SupervisorStub do
    def start_child(_application_id), do: {:ok, :stub}
  end

  defp created(id \\ "11111111-1111-1111-1111-111111111111") do
    {:ok,
     %{
       "id" => id,
       "company" => "Tailscale",
       "role_title" => "Head of Communications",
       "state" => "identified",
       "history" => []
     }}
  end

  defp envelope(payload, extra \\ %{}) do
    Map.merge(
      %{
        "event_id" => "22222222-2222-2222-2222-222222222222",
        "event" => "job.application.create",
        "schema_version" => "1.0",
        "timestamp" => "2026-12-13T10:00:00Z",
        "source" => "liveview_surface",
        "source_node" => "air",
        "triggered_by" => "probe",
        "payload" => payload
      },
      extra
    )
  end

  describe "handle_create/1 hands the store a complete payload" do
    test "the envelope's tenant and user reach the store" do
      test_pid = self()

      expect(BotArmyJobApplications.ApplicationStoreMock, :create, fn payload ->
        send(test_pid, {:store_payload, payload})
        created()
      end)

      ApplicationHandler.handle_create(
        envelope(
          %{"company" => "Tailscale", "role_title" => "Head of Communications"},
          %{
            "tenant_id" => "00000000-0000-0000-0000-000000000001",
            "user_id" => "00000000-0000-0000-0000-000000000002"
          }
        )
      )

      assert_received {:store_payload, payload}
      assert payload["tenant_id"] == "00000000-0000-0000-0000-000000000001"
      assert payload["user_id"] == "00000000-0000-0000-0000-000000000002"
    end

    test "an envelope with no tenant still gets the single-tenant default" do
      test_pid = self()

      expect(BotArmyJobApplications.ApplicationStoreMock, :create, fn payload ->
        send(test_pid, {:store_payload, payload})
        created()
      end)

      ApplicationHandler.handle_create(
        envelope(%{"company" => "Tailscale", "role_title" => "Head of Communications"})
      )

      assert_received {:store_payload, payload}

      assert payload["tenant_id"] ==
               BotArmyLibraryCore.Tenant.default_tenant_id()
    end

    test "a listing_id is enriched from the listing, and the tenant survives it" do
      test_pid = self()

      stub(BotArmyJobApplications.ListingStoreMock, :get, fn _tenant_id, _listing_id ->
        {:ok,
         %{
           "company" => "Together AI",
           "role_title" => "Solutions Architect",
           "jd_url" => "https://example.invalid/posting"
         }}
      end)

      expect(BotArmyJobApplications.ApplicationStoreMock, :create, fn payload ->
        send(test_pid, {:store_payload, payload})
        created()
      end)

      ApplicationHandler.handle_create(
        envelope(%{"listing_id" => "cf62b450-870a-4b70-aae3-0dcb60ccca89"})
      )

      assert_received {:store_payload, payload}
      assert payload["tenant_id"] == BotArmyLibraryCore.Tenant.default_tenant_id()
      assert payload["company"] == "Together AI"
      assert payload["jd_url"] == "https://example.invalid/posting"
    end

    test "a store refusal is reported, not raised" do
      expect(BotArmyJobApplications.ApplicationStoreMock, :create, fn _payload ->
        {:error, :database_error}
      end)

      assert :ok =
               ApplicationHandler.handle_create(
                 envelope(%{"company" => "Tailscale", "role_title" => "Head of Communications"})
               )
    end
  end
end
