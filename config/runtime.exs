import Config

# The salt-rendered config file has to be put somewhere before it can be read: the launchd
# wrapper deliberately skips sourcing an Elixir `%{}` file (it is not shell), and
# `ConfigLoader.get/2` reads `:config_data` from this app's env and then `System.get_env/1` —
# so without these two lines every pillar knob in this file is inert and the release quietly
# runs on its compiled defaults. Measured across the fleet 2026-10-24 (gtd 33c845f5): on
# wife_care the file named the 27B for the press and the running VM answered `nil`, so the
# press silently used the 4B. A bot that reads `ConfigLoader` without loading it reads
# nothing. Guarded off `:test` because a test run has no rendered file and no business
# reading the node's credentials.
if config_env() != :test do
  config_data = BotArmyLibraryRuntime.ConfigLoader.load_config()
  Application.put_env(:bot_army_library_runtime, :config_data, config_data)
end

# Runtime configuration — evaluated when the app starts, not at compile time
# This allows environment variables set by launchd/Salt to be read properly

# Database configuration at runtime
# Priority: BOT_ARMY_JOB_APPLICATIONS_DB_* (set by Salt/Jenkins) > DATABASE_* (from .env for local dev) > defaults
if config_env() != :test do
  alias BotArmyLibraryRuntime.Ecto.RuntimeDbConfig

  db_config =
    RuntimeDbConfig.resolve("BOT_ARMY_JOB_APPLICATIONS",
      database: "ergon_job_applications_dev",
      port: 30006
    )

  config(
    :bot_army_job_applications,
    BotArmyJobApplications.Repo,
    Keyword.merge(
      Keyword.put(
        db_config,
        :pool_size,
        RuntimeDbConfig.pool_size("BOT_ARMY_JOB_APPLICATIONS", 10)
      ),
      ssl: false
    )
  )
end

# Ingestion boards configuration at runtime
# Source: INGESTION_BOARDS_JSON env var (set by Salt pillar via launchd)
# Format: JSON array like [{"source":"greenhouse","board_token":"stripe","company_name":"Stripe"}]
ingestion_boards =
  case BotArmyLibraryRuntime.ConfigLoader.get("INGESTION_BOARDS_JSON") do
    nil ->
      []

    json_str ->
      case Jason.decode(json_str) do
        {:ok, boards} when is_list(boards) -> boards
        _ -> []
      end
  end

config :bot_army_job_applications, :ingestion_boards, ingestion_boards

# Which PARA resumes the radar scores against.
# Source: RESUME_PARA_PATHS env var (set by Salt), a JSON array of PARA-relative
# paths. The bot reads them through `para.fs.read` — the vault is on air, not on
# this node's disk — and caches the parsed profile. Empty/absent falls back to
# the default list in `Scoring.ResumeProfile`.
resume_para_paths =
  case BotArmyLibraryRuntime.ConfigLoader.get("RESUME_PARA_PATHS") do
    nil ->
      nil

    json_str ->
      case Jason.decode(json_str) do
        {:ok, paths} when is_list(paths) -> Enum.filter(paths, &is_binary/1)
        _ -> nil
      end
  end

if is_list(resume_para_paths) and resume_para_paths != [] do
  config :bot_army_job_applications, :resume_para_paths, resume_para_paths
end
