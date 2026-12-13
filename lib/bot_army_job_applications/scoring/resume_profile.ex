defmodule BotArmyJobApplications.Scoring.ResumeProfile do
  @moduledoc """
  Holds the parsed resume profile, fetched from PARA and cached.

  Fetching at boot and on an interval — instead of per listing — is the whole
  reason scoring 2500 listings is affordable: the expensive part (a NATS read
  and a parse) happens once, and each score is then pure string matching.

  Three states, and they are distinguishable on purpose:

    * `{:ok, profile}` — a resume was read and parsed; score with it
    * `{:error, reason}` — nothing readable yet; the caller stores `nil`
    * never started — same as an error, and never a crash

  A vault that is briefly unreachable must not permanently disable ranking, so a
  failed load retries sooner than a successful one refreshes.
  """

  use GenServer

  require Logger

  alias BotArmyJobApplications.Scoring.Profile

  @name __MODULE__
  @refresh_ms 6 * 60 * 60 * 1000
  @retry_ms 5 * 60 * 1000
  @call_timeout 5_000

  # Only paths that exist in the vault. `RESUME_PARA_PATHS` overrides this
  # without a release.
  #
  # `abby_malson_agentic_ai_resume.md` was removed from this list on 2026-12-13
  # because every load logged a failed read for it. The file was in the vault the
  # whole time: two `para_bot` responders answer `para.fs.read`, air's reading
  # /opt/bot_army/personal_os and mini's reading /opt/ergon/second_brain/ — a copy
  # frozen on 2026-08-24 — and requests round-robin between them, so the read
  # failed one turn in three. The pillar is corrected (pillar/mini.sls), so the
  # best-matching resume is listed again. A failed read for a file the vault holds
  # is evidence about the responder, not about the file.
  @default_paths [
    "projects/Job_Search/abby_malson_agentic_ai_resume.md",
    "projects/Job_Search/abby_malson_resume.md",
    "projects/Job_Search/abby malson resume forward deployed.md"
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, @name))
  end

  @doc "The current profile, or why there is none."
  @spec profile(GenServer.server()) :: {:ok, Profile.t()} | {:error, term()}
  def profile(server \\ @name) do
    GenServer.call(server, :profile, @call_timeout)
  catch
    :exit, reason -> {:error, {:profile_unavailable, reason}}
  end

  @doc "Refetch and reparse now. Returns the new profile or the failure."
  def refresh(server \\ @name) do
    GenServer.call(server, :refresh, 60_000)
  catch
    :exit, reason -> {:error, {:profile_unavailable, reason}}
  end

  @doc "What the last load did — for the health door and the operator."
  def status(server \\ @name) do
    GenServer.call(server, :status, @call_timeout)
  catch
    :exit, reason -> %{state: :not_running, error: reason}
  end

  @doc "The PARA paths this profile is built from."
  def paths(server \\ @name) do
    GenServer.call(server, :paths, @call_timeout)
  catch
    :exit, _ -> configured_paths()
  end

  @impl true
  def init(opts) do
    state = %{
      paths: Keyword.get(opts, :paths, configured_paths()),
      reader: Keyword.get(opts, :reader, configured_reader()),
      profile: nil,
      error: nil,
      loaded_at: nil
    }

    # Load out of band: a slow vault must not delay the supervision tree, and
    # the bot must still answer health while it waits.
    send(self(), :load)
    {:ok, state}
  end

  @impl true
  def handle_info(:load, state) do
    case load(state) do
      {:ok, profile} ->
        Logger.info(
          "Resume profile loaded from #{length(profile.sources)} resume(s): " <>
            "#{length(profile.skills)} skills, families #{Enum.join(profile.families, ", ")}"
        )

        {:noreply,
         schedule(%{state | profile: profile, error: nil, loaded_at: now()}, @refresh_ms)}

      {:error, reason} ->
        Logger.warning(
          "Resume profile unavailable (#{inspect(reason)}); listings will be stored with " <>
            "fit_score NULL and retried in #{div(@retry_ms, 60_000)}m"
        )

        {:noreply, schedule(%{state | error: reason}, @retry_ms)}
    end
  end

  @impl true
  def handle_call(:profile, _from, state) do
    case state.profile do
      nil -> {:reply, {:error, state.error || :not_loaded}, state}
      profile -> {:reply, {:ok, profile}, state}
    end
  end

  def handle_call(:refresh, _from, state) do
    case load(state) do
      {:ok, profile} ->
        {:reply, {:ok, profile},
         schedule(%{state | profile: profile, error: nil, loaded_at: now()}, @refresh_ms)}

      {:error, reason} ->
        # A refresh that fails does not throw away a profile that worked: an
        # unusable number is worse than a slightly old one, and the UI can see
        # `loaded_at`.
        {:reply, {:error, reason}, %{state | error: reason}}
    end
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       state: if(state.profile, do: :loaded, else: :unavailable),
       skills: length((state.profile && state.profile.skills) || []),
       families: (state.profile && state.profile.families) || [],
       seniority: state.profile && state.profile.seniority,
       # Which resumes actually parsed. Empty is a real state: nothing was
       # readable, and a caller must be able to tell that from "no data yet".
       sources: (state.profile && state.profile.sources) || [],
       loaded_at: state.loaded_at,
       error: state.error,
       paths: state.paths
     }, state}
  end

  def handle_call(:paths, _from, state), do: {:reply, state.paths, state}

  defp load(state) do
    {docs, failures} =
      Enum.reduce(state.paths, {[], []}, fn path, {docs, failures} ->
        case state.reader.read(path) do
          {:ok, markdown} -> {docs ++ [{path, markdown}], failures}
          {:error, reason} -> {docs, failures ++ [{path, reason}]}
        end
      end)

    case Profile.from_markdowns(docs) do
      {:ok, profile} -> {:ok, %{profile | sources: Enum.map(docs, &elem(&1, 0))}}
      {:error, reason} -> {:error, {reason, failures}}
    end
  end

  defp schedule(state, ms) do
    if state[:timer], do: Process.cancel_timer(state.timer)
    Map.put(state, :timer, Process.send_after(self(), :load, ms))
  end

  defp now, do: DateTime.utc_now()

  defp configured_paths do
    case Application.get_env(:bot_army_job_applications, :resume_para_paths) do
      paths when is_list(paths) and paths != [] -> paths
      _ -> @default_paths
    end
  end

  defp configured_reader do
    Application.get_env(
      :bot_army_job_applications,
      :resume_reader,
      BotArmyJobApplications.Scoring.ParaReader
    )
  end
end
