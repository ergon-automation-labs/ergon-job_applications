defmodule BotArmyJobApplications.ApplicationSupervisor do
  @moduledoc """
  DynamicSupervisor for ApplicationServer processes.

  On initialization, queries the database for all non-terminal applications
  and starts one ApplicationServer per result.
  """

  use DynamicSupervisor
  import Ecto.Query
  require Logger

  def start_link(init_arg) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    Logger.info("ApplicationSupervisor starting")

    # Load all non-terminal applications from database with retries
    # (Repo may not be fully initialized yet). This is an optimisation, not a
    # correctness requirement: `ApplicationServer` starts a missing child on
    # demand, so a hydration that gives up only costs the first request a
    # slightly longer wait.
    load_applications_with_retries(6)

    DynamicSupervisor.init(strategy: :one_for_one)
  end

  defp load_applications_with_retries(retries_left) do
    terminal_states =
      BotArmyJobApplications.Commands.all_states()
      |> Enum.filter(&BotArmyJobApplications.Commands.terminal?/1)

    applications =
      BotArmyJobApplications.Repo.all(
        from(app in BotArmyJobApplications.Schemas.Application,
          where: app.state not in ^terminal_states
        )
      )

    # Start one ApplicationServer per non-terminal application
    Enum.each(applications, fn app ->
      start_child(app.id)
    end)

    Logger.info("Started #{length(applications)} ApplicationServers from database")
  rescue
    e ->
      if retries_left > 0 do
        Logger.debug(
          "Database not ready, retrying in 500ms (#{retries_left} retries left): #{inspect(e)}"
        )

        Process.sleep(500)
        load_applications_with_retries(retries_left - 1)
      else
        Logger.error(
          "Could not load applications at boot: #{inspect(e)}. " <>
            "Existing applications have no ApplicationServer yet; each one is " <>
            "started on demand the first time a request names it."
        )
      end
  end

  @doc """
  Start a new ApplicationServer for the given application ID.
  """
  def start_child(application_id) do
    DynamicSupervisor.start_child(
      __MODULE__,
      {BotArmyJobApplications.ApplicationServer, application_id}
    )
  end

  @doc """
  Stop an ApplicationServer by application ID.
  """
  def stop_child(application_id) do
    case Registry.lookup(BotArmyJobApplications.ApplicationRegistry, application_id) do
      [] ->
        {:error, :not_found}

      [{pid, _}] ->
        DynamicSupervisor.terminate_child(__MODULE__, pid)
    end
  end
end
