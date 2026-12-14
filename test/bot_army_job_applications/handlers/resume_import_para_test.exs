defmodule BotArmyJobApplications.ResumeImportHandlerParaTest do
  @moduledoc """
  The vault import: the radar scores against resumes in PARA, so the application
  surface has to be able to show — and generate artifacts from — those same
  resumes. These tests pin the branch that reads the vault instead of the local
  disk, the two things that make it safe to press twice (idempotent on
  `para_path`, and a vault that cannot be read is an error rather than an empty
  resume), and the reply shape `llm.request.chat` actually answers with.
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
      send(:persistent_term.get({__MODULE__, :test_pid}, self()), {:stored, payload, metadata})
      {:ok, Map.put(payload, "id", "new-resume-id")}
    end

    def replace_full(tenant_id, resume_id, payload) do
      send(
        :persistent_term.get({__MODULE__, :test_pid}, self()),
        {:replaced, tenant_id, resume_id, payload}
      )

      {:ok, Map.put(payload, "id", resume_id)}
    end
  end

  # The real llm answer, captured from `llm.request.chat`: a flat map with
  # `content`, no `ok` key, and the JSON as a string.
  defmodule Asker do
    @moduledoc false
    def ask(_payload) do
      case :persistent_term.get({__MODULE__, :reply}, {:error, :unset}) do
        {:ok, reply} -> {:ok, reply}
        other -> other
      end
    end
  end

  @parsed %{
    "identity" => %{"name" => "Abigayle Malson", "summary" => "SRE"},
    "roles" => [%{"title" => "SRE", "company" => "CoreWeave"}],
    "skills" => [%{"name" => "kubernetes"}]
  }

  @reply %{"content" => Jason.encode!(@parsed), "model_used" => "gemma4:31b-cloud"}

  setup do
    previous = %{
      reader: Application.get_env(:bot_army_job_applications, :resume_reader),
      store: Application.get_env(:bot_army_job_applications, :resume_store),
      asker: Application.get_env(:bot_army_job_applications, :resume_llm_asker)
    }

    Application.put_env(:bot_army_job_applications, :resume_reader, Reader)
    Application.put_env(:bot_army_job_applications, :resume_store, Store)
    Application.put_env(:bot_army_job_applications, :resume_llm_asker, Asker)

    :persistent_term.put({Reader, :reply}, {:ok, "# Abigayle Malson\n\nSRE at CoreWeave"})
    :persistent_term.put({Store, :list}, {:ok, []})
    :persistent_term.put({Store, :test_pid}, self())
    :persistent_term.put({Asker, :reply}, {:ok, @reply})

    on_exit(fn ->
      restore(:resume_reader, previous.reader)
      restore(:resume_store, previous.store)
      restore(:resume_llm_asker, previous.asker)

      for key <- [{Reader, :reply}, {Store, :list}, {Store, :test_pid}, {Asker, :reply}],
          do: :persistent_term.erase(key)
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

    refute_received {:stored, _, _}
  end

  test "the vault text is parsed and stored, with the vault path as its provenance" do
    assert %{"ok" => true, "resume_id" => "new-resume-id", "para_path" => @path} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    assert_received {:stored, payload, metadata}
    assert payload["identity"]["name"] == "Abigayle Malson"
    assert metadata["file_path"] == @path
    assert metadata["tenant_id"] == @tenant
  end

  test "an envelope-shaped request reaches the vault, not the file branch" do
    # Every caller in the fleet wraps its payload in the envelope. `para_path`
    # was read off the top level, so the wire form of this request fell through
    # to the file branch and answered "missing file_path" — the vault import was
    # unreachable except by a hand-written bare body.
    assert %{"ok" => true, "resume_id" => "new-resume-id", "para_path" => @path} =
             ResumeImportHandler.handle_import(
               %{
                 "event_id" => "e1",
                 "event" => "job.resume.import",
                 "tenant_id" => @tenant,
                 "user_id" => "00000000-0000-0000-0000-000000000002",
                 "payload" => %{"para_path" => @path}
               },
               nil
             )

    assert_received {:stored, _payload, metadata}
    assert metadata["tenant_id"] == @tenant
  end

  test "an already-imported path returns the existing resume instead of a duplicate" do
    :persistent_term.put({Store, :list}, {:ok, [%{"id" => "kept", "source_file_path" => @path}]})

    assert %{"ok" => true, "resume_id" => "kept", "skipped" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    refute_received {:stored, _, _}
  end

  test "an unreadable vault fails; it does not store an empty resume" do
    :persistent_term.put({Reader, :reply}, {:error, {:refused, "path is not a file"}})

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

  test "the bullets the model returns are what gets stored, not just titles" do
    parsed = %{
      @parsed
      | "roles" => [
          %{
            "title" => "SRE",
            "company" => "CoreWeave",
            "bullets" => [
              %{"text" => "**K8s**: ran the fleet"},
              "- **On-call**: halved MTTR"
            ]
          }
        ]
    }

    :persistent_term.put({Asker, :reply}, {:ok, %{"content" => Jason.encode!(parsed)}})

    assert %{"ok" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    assert_received {:stored, payload, _metadata}
    assert [%{"bullets" => bullets}] = payload["roles"]
    assert bullets == ["**K8s**: ran the fleet", "- **On-call**: halved MTTR"]
  end

  test "the contact line, education and earlier roles survive the parse" do
    # These three are what makes a resume answerable and credible, and the prompt
    # only asked for a name and a summary: a letter to a hiring manager had no way
    # to reply, and the variant claimed 25+ years with no roles older than 2015.
    parsed = %{
      @parsed
      | "identity" => %{
          "name" => "Abigayle Malson",
          "summary" => "SRE",
          "contact" => %{
            "phone" => " 303-726-3059 ",
            "email" => "august.malson@gmail.com",
            "linkedin" => "linkedin.com/in/abbymalson"
          },
          "education" => [
            %{
              "degree" => "Bachelor of Science, Computer Science",
              "school" => "East Carolina University",
              "location" => "Greenville, North Carolina",
              "minor" => "Business Administration Minor"
            },
            "Certificate, Machine Learning — Cornell University"
          ],
          "earlier_roles" => [
            "Developer – Research Square",
            %{"title" => "Web Designer", "company" => "EPA"}
          ]
        }
    }

    :persistent_term.put({Asker, :reply}, {:ok, %{"content" => Jason.encode!(parsed)}})

    assert %{"ok" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    assert_received {:stored, payload, _metadata}
    identity = payload["identity"]

    assert identity["contact"]["phone"] == "303-726-3059"
    assert identity["contact"]["email"] == "august.malson@gmail.com"

    assert [first, second] = identity["education"]
    assert first["credential"] == "Bachelor of Science, Computer Science"
    assert first["institution"] == "East Carolina University"
    assert first["details"] == "Business Administration Minor"
    assert second["credential"] == "Certificate, Machine Learning — Cornell University"

    assert [
             %{"title" => "Developer", "company" => "Research Square"},
             %{"title" => "Web Designer"}
           ] =
             identity["earlier_roles"]
  end

  test "a parse shaped like the source table still imports" do
    # The vault resume's skills section is a two-column table and its experience
    # section is called "Professional Experience", so a parse of it can answer
    # `"experience"` and `"skills": {"Category": [...]}`. Requiring `roles` and a
    # list of skills refused the whole resume over its topology.
    parsed = %{
      "name" => "Abigayle Malson",
      "summary" => "SRE",
      "contact" => %{"email" => "august.malson@gmail.com"},
      "education" => [%{"credential" => "BS Computer Science", "school" => "East Carolina"}],
      "experience" => [
        %{"title" => "SRE", "company" => "CoreWeave", "bullets" => ["- Ran the fleet"]}
      ],
      "skills" => %{
        "Configuration Management" => ["SaltStack", "Ansible"],
        "Cloud" => ["AWS (EC2, EKS)"]
      }
    }

    :persistent_term.put({Asker, :reply}, {:ok, %{"content" => Jason.encode!(parsed)}})

    assert %{"ok" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    assert_received {:stored, payload, _metadata}
    assert [%{"title" => "SRE", "bullets" => ["- Ran the fleet"]}] = payload["roles"]

    assert Enum.sort(Enum.map(payload["skills"], & &1["name"])) ==
             ["AWS (EC2, EKS)", "Ansible", "SaltStack"]

    assert payload["identity"]["education"] == [
             %{
               "credential" => "BS Computer Science",
               "institution" => "East Carolina",
               "location" => "",
               "details" => ""
             }
           ]

    assert payload["identity"]["contact"]["email"] == "august.malson@gmail.com"
  end

  test "a parse with no education section stores empty lists, not nulls" do
    assert %{"ok" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    assert_received {:stored, payload, _metadata}
    assert payload["identity"]["education"] == []
    assert payload["identity"]["earlier_roles"] == []
    assert payload["identity"]["contact"] == %{"phone" => "", "email" => "", "linkedin" => ""}
  end

  test "a role with no bullets is stored with an empty list, not a missing key" do
    assert %{"ok" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    assert_received {:stored, payload, _metadata}
    assert Enum.all?(payload["roles"], &Map.has_key?(&1, "bullets"))
  end

  test "a date a model writes as a range becomes a date or nothing, never invalid" do
    parsed = %{
      @parsed
      | "roles" => [
          %{
            "title" => "SRE",
            "company" => "CoreWeave",
            "start_date" => "2019 – 2026",
            "end_date" => "Present"
          }
        ]
    }

    :persistent_term.put({Asker, :reply}, {:ok, %{"content" => Jason.encode!(parsed)}})

    assert %{"ok" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant},
               nil
             )

    assert_received {:stored, payload, _metadata}
    assert [role] = payload["roles"]
    assert role["start_date"] == "2019-01-01"
    assert role["end_date"] == nil
  end

  test "force re-reads an imported path and replaces the parsed derivative" do
    :persistent_term.put({Store, :list}, {:ok, [%{"id" => "kept", "source_file_path" => @path}]})

    assert %{"ok" => true, "resume_id" => "kept", "replaced" => true} =
             ResumeImportHandler.handle_import(
               %{"para_path" => @path, "tenant_id" => @tenant, "force" => true},
               nil
             )

    assert_received {:replaced, @tenant, "kept", payload}
    assert [_role] = payload["roles"]
    refute_received {:stored, _, _}
  end

  describe "extract_json_from_response/1" do
    test "reads content, the shape llm.request.chat actually answers with" do
      assert {:ok, parsed} = ResumeImportHandler.extract_json_from_response(@reply)
      assert parsed["identity"]["name"] == "Abigayle Malson"
    end

    test "unwraps a fenced json block in prose" do
      reply = %{"content" => "Here it is:\n```json\n#{Jason.encode!(@parsed)}\n```\nThanks!"}

      assert {:ok, parsed} = ResumeImportHandler.extract_json_from_response(reply)
      assert parsed["roles"] == [%{"title" => "SRE", "company" => "CoreWeave"}]
    end

    test "still accepts the older data/response wrappers" do
      assert {:ok, _} =
               ResumeImportHandler.extract_json_from_response(%{"data" => @parsed})

      assert {:ok, _} =
               ResumeImportHandler.extract_json_from_response(%{
                 "data" => %{"response" => Jason.encode!(@parsed)}
               })
    end

    test "an llm refusal is an error, not an empty resume" do
      refusal = %{"code" => "validation_error", "error" => "missing_prompt", "ok" => false}

      assert {:error, _} = ResumeImportHandler.extract_json_from_response(refusal)
    end
  end
end
