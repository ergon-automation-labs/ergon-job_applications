defmodule BotArmyJobApplications.ResumeStore do
  @moduledoc """
  Resume storage GenServer.

  Maintains an in-memory cache of resumes loaded from the database.
  Provides CRUD operations that update both cache and persistence layer.
  get/1 returns a hydrated resume (roles with bullets, skills) for artifact generation.
  """

  use GenServer
  require Logger
  import Ecto.Query

  alias BotArmyJobApplications.Repo
  alias BotArmyJobApplications.Schemas.Resume
  alias BotArmyJobApplications.Schemas.ResumeBullet
  alias BotArmyJobApplications.Schemas.ResumeRole
  alias BotArmyJobApplications.Schemas.Skill

  @server __MODULE__

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: @server)
  end

  def create(payload) when is_map(payload) do
    GenServer.call(@server, {:create, payload})
  end

  def create_from_parsed(parsed_data, file_metadata)
      when is_map(parsed_data) and is_map(file_metadata) do
    GenServer.call(@server, {:create_from_parsed, parsed_data, file_metadata})
  end

  def update(tenant_id, resume_id, payload)
      when is_binary(tenant_id) and is_binary(resume_id) and is_map(payload) do
    GenServer.call(@server, {:update, tenant_id, resume_id, payload})
  end

  def replace_full(tenant_id, resume_id, parsed_data)
      when is_binary(tenant_id) and is_binary(resume_id) and is_map(parsed_data) do
    GenServer.call(@server, {:replace_full, tenant_id, resume_id, parsed_data})
  end

  def delete(tenant_id, resume_id) when is_binary(tenant_id) and is_binary(resume_id) do
    GenServer.call(@server, {:delete, tenant_id, resume_id})
  end

  def get(tenant_id, resume_id) when is_binary(tenant_id) and is_binary(resume_id) do
    GenServer.call(@server, {:get, tenant_id, resume_id})
  end

  def list(tenant_id) when is_binary(tenant_id) do
    GenServer.call(@server, {:list, tenant_id})
  end

  def clear do
    GenServer.call(@server, :clear)
  end

  @impl true
  def init(_opts) do
    Logger.info("ResumeStore started")

    state =
      try do
        resumes = Repo.all(Resume)

        Enum.reduce(resumes, %{}, fn resume, acc ->
          Map.put(acc, resume.id |> to_string(), schema_to_map(resume))
        end)
      rescue
        _ ->
          Logger.warning("Could not load resumes from database. Starting with empty state.")
          %{}
      end

    {:ok, state}
  end

  @impl true
  def handle_call({:create, payload}, _from, state) do
    resume_id = Ecto.UUID.generate()

    changeset =
      Resume.changeset(
        %Resume{id: resume_id},
        %{
          "tenant_id" => payload["tenant_id"],
          "user_id" => Map.get(payload, "user_id"),
          "identity" => payload["identity"],
          "metadata" => Map.get(payload, "metadata")
        }
      )

    case Repo.insert(changeset) do
      {:ok, db_resume} ->
        resume = schema_to_map(db_resume)
        new_state = Map.put(state, resume_id, resume)
        Logger.info("Created resume in database: #{resume_id}")
        {:reply, {:ok, resume}, new_state}

      {:error, changeset} ->
        Logger.error("Failed to create resume: #{inspect(changeset.errors)}")
        {:reply, {:error, :database_error}, state}
    end
  end

  @impl true
  def handle_call({:create_from_parsed, parsed_data, file_metadata}, _from, state) do
    resume_id = Ecto.UUID.generate()
    identity = Map.get(parsed_data, "identity", %{})
    tenant_id = file_metadata["tenant_id"]

    changeset =
      Resume.changeset(
        %Resume{id: resume_id},
        %{
          "tenant_id" => tenant_id,
          "user_id" => Map.get(file_metadata, "user_id"),
          "identity" => identity,
          "metadata" => %{},
          "source_file_path" => Map.get(file_metadata, "file_path"),
          "original_filename" => Map.get(file_metadata, "original_filename")
        }
      )

    # A database constraint violation raises out of the transaction, and an
    # unhandled raise here takes the whole store down (it restarts, and the
    # caller's `GenServer.call` dies with `:exit` instead of getting an error).
    # One bad resume is not a reason to lose every loaded resume.
    #
    # The transaction's function returns the schema itself, not `{:ok, schema}`:
    # `Repo.transaction/1` already wraps the result in `{:ok, _}`, so the extra
    # tuple made the success branch hand `{:ok, %Resume{}}` to `schema_to_map/1`
    # and the store crashed on the happy path instead of storing anything.
    result =
      try do
        Repo.transaction(fn ->
          case Repo.insert(changeset) do
            {:ok, db_resume} ->
              user_id = Map.get(file_metadata, "user_id")

              create_roles_and_bullets!(resume_id, parsed_data, tenant_id, user_id)
              create_skills!(resume_id, parsed_data, tenant_id, user_id)
              db_resume

            {:error, changeset} ->
              Repo.rollback(changeset)
          end
        end)
      rescue
        error -> {:error, error}
      end

    case result do
      {:ok, db_resume} ->
        # Hydrated, so the reply carries the roles, bullets and skills that were
        # just written. `schema_to_map/1` is only the row; a caller that stored a
        # resume and got back a map with no `roles` key cannot tell a role-less
        # resume from a failed parse.
        resume = hydrate_resume(resume_id, schema_to_map(db_resume))
        new_state = Map.put(state, resume_id, resume)
        Logger.info("Created resume from parsed data: #{resume_id}")
        {:reply, {:ok, resume}, new_state}

      {:error, reason} ->
        Logger.error("Failed to create resume from parsed data: #{inspect(reason)}")
        {:reply, {:error, :database_error}, state}
    end
  end

  @impl true
  def handle_call({:update, tenant_id, resume_id, payload}, _from, state) do
    case Map.get(state, resume_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      resume ->
        if resume["tenant_id"] != tenant_id do
          {:reply, {:error, :not_found}, state}
        else
          resume_uuid = Ecto.UUID.cast!(resume_id)

          db_resume =
            Repo.get(Resume, resume_uuid)

          if db_resume do
            changeset =
              Resume.changeset(
                db_resume,
                %{
                  "identity" => Map.get(payload, "identity", db_resume.identity),
                  "metadata" => Map.get(payload, "metadata", db_resume.metadata)
                }
              )

            case Repo.update(changeset) do
              {:ok, updated_db_resume} ->
                updated_resume = schema_to_map(updated_db_resume)
                new_state = Map.put(state, resume_id, updated_resume)
                Logger.info("Updated resume in database: #{resume_id}")
                {:reply, {:ok, updated_resume}, new_state}

              {:error, changeset} ->
                Logger.error("Failed to update resume: #{inspect(changeset.errors)}")
                {:reply, {:error, :database_error}, state}
            end
          else
            {:reply, {:error, :not_found}, state}
          end
        end
    end
  end

  @impl true
  def handle_call({:replace_full, tenant_id, resume_id, parsed_data}, _from, state) do
    case Map.get(state, resume_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      resume ->
        if resume["tenant_id"] != tenant_id do
          {:reply, {:error, :not_found}, state}
        else
          resume_uuid = Ecto.UUID.cast!(resume_id)

          db_resume =
            Repo.get(Resume, resume_uuid)

          if db_resume do
            identity = Map.get(parsed_data, "identity", %{})

            changeset =
              Resume.changeset(
                db_resume,
                %{
                  "identity" => identity,
                  "metadata" => Map.get(parsed_data, "metadata", %{})
                }
              )

            result =
              try do
                Repo.transaction(fn ->
                  case Repo.update(changeset) do
                    {:ok, updated_db_resume} ->
                      # Bullets hang off role ids, and a replaced role gets a new id,
                      # so deleting the roles without their bullets orphans a
                      # generation of them on every replace. `resume_bullets.role_id`
                      # is varchar and `resume_roles.id` is uuid — compared in SQL the
                      # server has no `varchar = uuid` operator and the whole
                      # transaction dies there — so ask for the ids as text.
                      role_ids = Enum.map(role_ids(resume_id), &to_string/1)
                      Repo.delete_all(from(b in ResumeBullet, where: b.role_id in ^role_ids))

                      Repo.delete_all(from(r in ResumeRole, where: r.resume_id == ^resume_id))
                      Repo.delete_all(from(s in Skill, where: s.resume_id == ^resume_id))

                      user_id = db_resume.user_id

                      create_roles_and_bullets!(resume_id, parsed_data, tenant_id, user_id)
                      create_skills!(resume_id, parsed_data, tenant_id, user_id)
                      updated_db_resume

                    {:error, changeset} ->
                      Repo.rollback(changeset)
                  end
                end)
              rescue
                # A raise here used to take the consumer with it: the store is a
                # GenServer and the caller was inside `GenServer.call`, so one bad
                # bullet row restarted the whole NATS consumer mid-import.
                error ->
                  Logger.error("replace_full raised: #{inspect(error)}")
                  {:error, error}
              end

            case result do
              {:ok, updated_db_resume} ->
                updated_resume = hydrate_resume(resume_id, schema_to_map(updated_db_resume))
                new_state = Map.put(state, resume_id, updated_resume)
                Logger.info("Replaced full resume in database: #{resume_id}")
                {:reply, {:ok, updated_resume}, new_state}

              {:error, reason} ->
                Logger.error("Failed to replace resume: #{inspect(reason)}")
                {:reply, {:error, :database_error}, state}
            end
          else
            {:reply, {:error, :not_found}, state}
          end
        end
    end
  end

  @impl true
  def handle_call({:delete, tenant_id, resume_id}, _from, state) do
    case Map.get(state, resume_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      resume ->
        if resume["tenant_id"] != tenant_id do
          {:reply, {:error, :not_found}, state}
        else
          resume_uuid = Ecto.UUID.cast!(resume_id)

          case Repo.transaction(fn ->
                 role_ids =
                   Repo.all(
                     from(r in ResumeRole,
                       where: r.resume_id == ^resume_id,
                       select: r.id
                     )
                   )

                 if Enum.any?(role_ids) do
                   Repo.delete_all(
                     from(b in ResumeBullet,
                       where: b.role_id in ^Enum.map(role_ids, &to_string/1)
                     )
                   )
                 end

                 Repo.delete_all(
                   from(r in ResumeRole,
                     where: r.resume_id == ^resume_id
                   )
                 )

                 Repo.delete_all(
                   from(s in Skill,
                     where: s.resume_id == ^resume_id
                   )
                 )

                 case Repo.delete_all(
                        from(r in Resume,
                          where: r.id == ^resume_uuid
                        )
                      ) do
                   {_count, _} -> :ok
                   _ -> Repo.rollback(:delete_failed)
                 end
               end) do
            {:ok, :ok} ->
              new_state = Map.delete(state, resume_id)
              Logger.info("Deleted resume and all related data: #{resume_id}")
              {:reply, :ok, new_state}

            {:error, reason} ->
              Logger.error("Failed to delete resume: #{inspect(reason)}")
              {:reply, {:error, :delete_failed}, state}
          end
        end
    end
  end

  @impl true
  def handle_call({:get, tenant_id, resume_id}, _from, state) do
    case Map.get(state, resume_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      resume ->
        if resume["tenant_id"] == tenant_id do
          hydrated = hydrate_resume(resume_id, resume)
          {:reply, {:ok, hydrated}, state}
        else
          {:reply, {:error, :not_found}, state}
        end
    end
  end

  @impl true
  def handle_call({:list, tenant_id}, _from, state) do
    # Hydrate all resumes (add roles and skills) for consistent data structure
    resumes =
      state
      |> Map.to_list()
      |> Enum.filter(fn {_resume_id, resume} -> resume["tenant_id"] == tenant_id end)
      |> Enum.map(fn {resume_id, resume} ->
        hydrate_resume(resume_id, resume)
      end)

    {:reply, {:ok, resumes}, state}
  end

  @impl true
  def handle_call(:clear, _from, _state) do
    Logger.debug("Clearing all resumes from database and state")
    Repo.delete_all(Resume)
    {:reply, :ok, %{}}
  end

  defp schema_to_map(%Resume{} = resume) do
    %{
      "id" => resume.id |> to_string(),
      "tenant_id" => resume.tenant_id |> to_string(),
      "user_id" => if(resume.user_id, do: resume.user_id |> to_string(), else: nil),
      "identity" => resume.identity,
      "metadata" => resume.metadata,
      "source_file_path" => resume.source_file_path,
      "original_filename" => resume.original_filename,
      "created_at" => resume.inserted_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601(),
      "updated_at" => resume.updated_at |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
    }
  end

  defp role_ids(resume_id) do
    Repo.all(
      from(r in ResumeRole,
        where: r.resume_id == ^resume_id,
        select: r.id
      )
    )
  end

  # Load roles (with bullets) and skills so ArtifactHandler/ResumeComposer get full resume
  defp hydrate_resume(resume_id, resume) do
    roles = load_roles_with_bullets(resume_id)
    skills = load_skills(resume_id)

    resume
    |> Map.put("roles", roles)
    |> Map.put("skills", skills)
  end

  defp load_roles_with_bullets(resume_id) do
    roles =
      Repo.all(
        from(r in ResumeRole,
          where: r.resume_id == ^resume_id,
          order_by: [asc: r.sort_order]
        )
      )

    Enum.map(roles, fn role ->
      role_id = role.id |> to_string()

      bullets =
        Repo.all(
          from(b in ResumeBullet,
            where: b.role_id == ^role_id,
            order_by: [asc: b.sort_order]
          )
        )
        |> Enum.map(&bullet_to_map/1)

      %{
        "id" => role_id,
        "title" => role.title,
        "company" => role.company,
        "start_date" => role.start_date,
        "end_date" => role.end_date,
        "framing_profiles" => role.framing_profiles,
        "bullets" => bullets
      }
    end)
  end

  defp bullet_to_map(b) do
    %{
      "id" => b.id |> to_string(),
      "text" => b.text,
      "alt_phrasings" => map_to_list(b.alt_phrasings),
      "tags" => map_to_list(b.tags),
      "metrics" => b.metrics,
      "strength" => b.strength
    }
  end

  defp load_skills(resume_id) do
    Repo.all(
      from(s in Skill,
        where: s.resume_id == ^resume_id
      )
    )
    |> Enum.map(fn s ->
      %{
        "id" => s.id |> to_string(),
        "name" => s.name,
        "tags" => map_to_list(s.tags),
        "proficiency" => s.proficiency,
        "years" => s.years
      }
    end)
  end

  defp map_to_list(nil), do: []
  defp map_to_list(m) when is_list(m), do: m
  defp map_to_list(m) when is_map(m), do: Map.values(m)

  # `resume_roles`, `resume_bullets` and `skills` all carry a NOT NULL `user_id`,
  # and the changesets cast it — the inserts simply never passed it, so every
  # import rolled back on the first role with a constraint violation. Nothing had
  # ever been stored, which is why the surface's resume list was empty.
  #
  # The parser is also a model, and a model asked for `[{"name": "..."}]` will
  # answer `["Salt, Terraform, ..."]` on the second run. Both shapes are accepted
  # here; `Map.get/3` on a bare string raised BadMapError and surfaced as a
  # `:database_error`.
  # The unique index is `(tenant_id, slug, is_active)` and nothing reads `slug`,
  # so it carries the resume id: the same skill on two resumes is two rows, and
  # `load_skills/1` still answers with exactly this resume's skills.
  defp skill_slug(resume_id, name) do
    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 80)

    "#{resume_id}-#{slug}"
  end

  defp skill_map(skill) when is_map(skill), do: skill
  defp skill_map(skill) when is_binary(skill), do: %{"name" => skill}
  defp skill_map(_), do: %{}

  defp skill_name(skill) when is_binary(skill), do: String.slice(skill, 0, 120)
  defp skill_name(skill), do: Map.get(skill_map(skill), "name", "")

  defp bullet_text(text) when is_binary(text), do: text
  defp bullet_text(other), do: to_string(other)

  # Helper for creating roles and bullets from parsed resume data
  # Transaction-safe variant: rolls back on any insert failure
  defp create_roles_and_bullets!(resume_id, parsed_data, tenant_id, user_id) do
    roles = Map.get(parsed_data, "roles", [])

    Enum.with_index(roles)
    |> Enum.each(fn {role, idx} ->
      role_changeset =
        ResumeRole.changeset(
          %ResumeRole{resume_id: resume_id},
          %{
            "tenant_id" => tenant_id,
            "user_id" => user_id,
            "title" => Map.get(role, "title", ""),
            "company" => Map.get(role, "company", ""),
            "start_date" => Map.get(role, "start_date"),
            "end_date" => Map.get(role, "end_date"),
            "sort_order" => idx
          }
        )

      case Repo.insert(role_changeset) do
        {:ok, db_role} ->
          bullets = Map.get(role, "bullets", [])

          Enum.with_index(bullets)
          |> Enum.each(fn {bullet, bullet_idx} ->
            bullet_changeset =
              ResumeBullet.changeset(
                %ResumeBullet{role_id: db_role.id},
                %{
                  "tenant_id" => tenant_id,
                  "user_id" => user_id,
                  "text" => bullet_text(bullet),
                  "sort_order" => bullet_idx
                }
              )

            case Repo.insert(bullet_changeset) do
              {:ok, _} -> :ok
              {:error, reason} -> Repo.rollback(reason)
            end
          end)

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)

    :ok
  end

  # Transaction-safe variant: rolls back on any insert failure
  defp create_skills!(resume_id, parsed_data, tenant_id, user_id) do
    skills = Map.get(parsed_data, "skills", [])

    Enum.each(skills, fn skill ->
      skill_changeset =
        Skill.changeset(
          %Skill{resume_id: resume_id},
          %{
            "tenant_id" => tenant_id,
            "user_id" => user_id,
            "name" => skill_name(skill),
            "proficiency" => Map.get(skill_map(skill), "proficiency", "intermediate"),
            "years" => Map.get(skill_map(skill), "years", 0),
            "slug" => skill_slug(resume_id, skill_name(skill)),
            "version" => 1,
            "is_active" => true
          }
        )

      case Repo.insert(skill_changeset) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end)

    :ok
  end
end
