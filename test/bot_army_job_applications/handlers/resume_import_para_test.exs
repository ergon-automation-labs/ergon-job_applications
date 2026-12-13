defmodule BotArmyJobApplications.ResumeImportHandlerParaTest do
  @moduledoc """
  The vault import: the radar scores against resumes in PARA, so the application
  surface has to be able to show — and generate artifacts from — those same
  resumes. These tests pin the branch that reads the vault instead of the local
  disk, and the two things that make it safe to press twice: it is idempotent on
  `para_path`, and a vault that cannot be read is an error, not an empty resume.
  """
  use ExUnit.Case, async: false

  alias BotArmyJobApplications.Handlers.ResumeImportHandler

  @tenant "00000000-0000-0000-0000-000000000001"
  @path "projects/Job_Search/abby_malson_resume.md"

  defmodule Reader do
    @moduledoc false
    def read(path) do
      case :persistent_term.get({__MODULE__, :reply}, {:error, :unset}) do
        {:ok, text} -> {:ok, text}
        other -> other
      end
    end
  end

  defmodule Store do
    @moduledoc false
    def list(_tenant), do: :persistent_term.get({__MODULE__, :list}, {:ok, []})

    def create_from_parsed(payload, metadata) do
      send(self(), {:stored, payload, metadata})
      {:ok, Map.put(payload, "id", "new-resume-id")}
    end
  end

  setup do
    previous_reader = Application.get_env(:bot_army_job_applications, :resume_reader)
    previous_store = Application.get_env(:bot_army_job_applications, :resume_store)

    Application.put_env(:bot_army_job_applications, :resume_reader, Reader)
    Application.put_env(:bot_army_job_applications, :resume_store, Store)
    :persistent_term.put({Reader, :reply}, {:ok, "# Abigayle Malson\n\nSRE"})
    :persistent_term.put({Store, :list}, {:ok, []})

    on_exit(fn ->
      restore(:resume_reader, previous_reader)
      restore(:resume_store, previous_store)
      :persistent_term.erase({Reader, :reply})
      :persistent_term.erase({Store, :list})
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:bot_army_job_applications, key)
  defp restore(key, value), do: Application.put_env(:bot_army_job_applications, key, value)

  test "a payload with no para_path reads as a file import, and both are validation" do
    assert %{"ok" => false, "stage" => "validation", "error" => error} =
             ResumeImportHandler.handle_import(%{"tenant_id" => @tenant}, nil)

    assert error in ["missing para_path", "missing file_path"]
  end

  test "a payload with no tenant_id is refused before anything is read" do
    assert %{"ok" => false, "stage" => "validation", "error" => "missing tenant_id"} =
             ResumeImportHandler.handle_import(%{"para_path" => @path}, nil)
  end

  test "an already-imported path returns the existing resume instead of a duplicate" do
    :persistent_term.put({Store, :list}, {:ok, [%{"id" => "kept", "source_file_path" => @path}]})

    assert %{"ok" => true, "resume_id" => "kept", "skipped" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )
  end

  test "an unreadable vault fails; it does not store an empty resume" do
    :persistent_term.put({Reader, :reply}, {:error, :enoent})

    assert %{"ok" => false, "stage" => "vault", "para_path" => @path} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    refute_received {:stored, _, _}
  end

  test "an empty vault file is an error, because an empty resume is a lie" do
    :persistent_term.put({Reader, :reply}, {:ok, "   \n\n"})

    assert %{"ok" => false, "stage" => "vault"} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )
  end

  test "with no NATS connection the parse fails loudly and nothing is stored" do
    assert %{"ok" => false, "stage" => "parsing"} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    refute_received {:stored, _, _}
  end
end
