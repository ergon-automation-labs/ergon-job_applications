defmodule BotArmyJobApplications.Scoring.ParaReader do
  @moduledoc """
  Reads one PARA file over NATS (`para.fs.read`).

  The resume lives in PARA, and PARA is not on this node's disk: the bot runs on
  mini and the vault is served by the bridge. Reading it over the door is the
  only thing that keeps "based on the resumes in PARA" true — a copy committed
  into the bot would drift the first time a resume was edited, and a copy
  rendered into the config would drift on the next deploy in the other
  direction.

  Failures are returned, never swallowed: an unreadable vault must leave the
  `fit_score` NULL (unmeasured) rather than 0 (measured and rejected).
  """

  @default_timeout_ms 15_000

  @doc "Fetch one file's contents. `path` is PARA-relative (`projects/...`)."
  @spec read(String.t()) :: {:ok, String.t()} | {:error, term()}
  def read(path) when is_binary(path) do
    case BotArmyLibraryRuntime.NATS.Publisher.request(
           "para.fs.read",
           %{"relative_path" => path},
           timeout_ms: timeout_ms()
         ) do
      {:ok, %{"ok" => true, "data" => %{"content" => content}}} when is_binary(content) ->
        {:ok, content}

      {:ok, %{"ok" => false} = reply} ->
        {:error, {:refused, reply["error"] || reply["code"]}}

      {:ok, other} ->
        {:error, {:unexpected_reply, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "How long a single `para.fs.read` may take before it counts as unreadable."
  def timeout_ms do
    Application.get_env(
      :bot_army_job_applications,
      :para_read_timeout_ms,
      @default_timeout_ms
    )
  end
end
