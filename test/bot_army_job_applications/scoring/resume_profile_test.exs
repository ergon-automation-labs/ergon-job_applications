defmodule BotArmyJobApplications.Scoring.ResumeProfileTest do
  use ExUnit.Case, async: false

  alias BotArmyJobApplications.Scoring.ResumeProfile

  @fixture Path.expand("../../fixtures/resume_sample.md", __DIR__)

  defmodule StubReader do
    def read(path) do
      case Application.get_env(:bot_army_job_applications, :test_resume_docs, %{})[path] do
        nil -> {:error, :not_found}
        content when is_binary(content) -> {:ok, content}
      end
    end
  end

  setup do
    Application.delete_env(:bot_army_job_applications, :test_resume_docs)
    on_exit(fn -> Application.delete_env(:bot_army_job_applications, :test_resume_docs) end)
    :ok
  end

  defp start_profile(paths) do
    start_supervised!({ResumeProfile, paths: paths, reader: StubReader, name: nil})
  end

  defp await_profile(pid, attempts \\ 100) do
    case ResumeProfile.profile(pid) do
      {:ok, profile} -> profile
      _ when attempts > 0 -> Process.sleep(10) && await_profile(pid, attempts - 1)
      other -> flunk("profile never loaded: #{inspect(other)}")
    end
  end

  defp stub(docs), do: Application.put_env(:bot_army_job_applications, :test_resume_docs, docs)

  test "loads the first readable resume and exposes its profile" do
    stub(%{"a.md" => File.read!(@fixture)})
    pid = start_profile(["a.md"])

    profile = await_profile(pid)
    assert "terraform" in profile.skills
    assert profile.sources == ["a.md"]
  end

  test "an unreadable path is skipped and the readable one is used" do
    stub(%{"b.md" => File.read!(@fixture)})
    pid = start_profile(["missing.md", "b.md"])

    profile = await_profile(pid)
    assert profile.sources == ["b.md"]

    status = ResumeProfile.status(pid)
    assert status.state == :loaded
    assert status.paths == ["missing.md", "b.md"]
    assert status.sources == ["b.md"]
  end

  test "no readable resume is an error the caller can store as NULL" do
    stub(%{})
    pid = start_profile(["missing.md"])

    assert {:error, reason} = ResumeProfile.profile(pid)
    assert {:no_readable_resume, [{"missing.md", :not_found}]} == reason

    status = ResumeProfile.status(pid)
    assert status.state == :unavailable
    assert status.error == reason
  end

  test "refresh replaces the profile when the vault changes" do
    stub(%{"a.md" => "# Person\n\n### Engineer\n"})
    pid = start_profile(["a.md"])

    profile = await_profile(pid)
    assert profile.skills == []

    stub(%{"a.md" => File.read!(@fixture)})
    assert {:ok, refreshed} = ResumeProfile.refresh(pid)
    assert "terraform" in refreshed.skills
    assert length(refreshed.skills) > length(profile.skills)
  end

  test "a failed refresh keeps the profile that worked" do
    stub(%{"a.md" => File.read!(@fixture)})
    pid = start_profile(["a.md"])
    await_profile(pid)

    stub(%{})
    assert {:error, _reason} = ResumeProfile.refresh(pid)

    assert {:ok, profile} = ResumeProfile.profile(pid)
    assert "terraform" in profile.skills
    assert ResumeProfile.status(pid).error != nil
  end

  test "asking a server that is not running is an error, not a crash" do
    assert {:error, {:profile_unavailable, _}} =
             ResumeProfile.profile(:resume_profile_not_started)
  end
end
