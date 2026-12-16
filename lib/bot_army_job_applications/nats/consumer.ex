defmodule BotArmyJobApplications.NATS.Consumer do
  @moduledoc """
  NATS consumer for Job Applications bot.

  Subscribes to:
  - job.application.create — new application
  - job.application.command.transition — state transitions
  - job.application.command.rank — ranking request
  - job.application.artifact.request — artifact generation
  - job.resume.upload — resume file upload
  - job.resume.list — list all resumes (request/reply)
  - job.resume.get — get single resume (request/reply)
  - job.resume.create — create resume from TUI (request/reply)
  - job.resume.update — update resume from TUI (request/reply)
  - job.resume.delete — delete resume (request/reply)
  - events.llm.completion.job_applications.* — typed LLM responses:
      - cover_letter — artifact cover letter generation
      - jd_analysis — artifact JD tag extraction
      - scoring — job recommendation scoring
      - resume_parse — resume file parsing
      - interview_prep — interview prep generation
  - job.pipeline.query — request/reply queries

  Phase 1 (manual pipeline): Minimal subscriptions for artifact generation.
  Phase 2 (email + discovery): Full email watcher and scraper integration.
  TUI Management: Resume CRUD via request/reply for surface.
  """

  use GenServer
  require Logger

  alias BotArmyJobApplications.Handlers.RecommendationHandler

  @reconnect_delay_ms 5000
  @version Mix.Project.config()[:version]
  @registry_heartbeat_ms 20_000

  @subjects [
    %{subject: "job.application.create", type: :subscribe, description: "Create application"},
    %{
      subject: "job.application.command.transition",
      type: :subscribe,
      description: "Transition application"
    },
    %{
      subject: "job.application.command.rank",
      type: :subscribe,
      description: "Rank applications"
    },
    %{subject: "job.application.get", type: :request_reply, description: "Get application"},
    %{subject: "job.application.list", type: :request_reply, description: "List applications"},
    %{subject: "job.listings.list", type: :request_reply, description: "List listings"},
    %{
      subject: "job.shortlist.push",
      type: :request_reply,
      description: "Push the top-ranked listings into the GTD inbox"
    },
    %{
      subject: "events.job.application.created",
      type: :publish,
      description: "Application created"
    },
    %{
      subject: "events.job.application.state.updated",
      type: :publish,
      description: "Application state updated"
    },
    %{
      subject: "events.job.application.artifact.result",
      type: :publish,
      description: "Artifact result"
    },
    %{
      subject: "events.job.application.resume_variant.result",
      type: :publish,
      description: "Resume variant result"
    },
    %{
      subject: "events.job.application.cover_letter.result",
      type: :publish,
      description: "Cover letter result"
    },
    %{
      subject: "events.job.application.interview_prep.result",
      type: :publish,
      description: "Interview prep result"
    },
    %{
      subject: "events.job.application.ranked",
      type: :publish,
      description: "Application ranked"
    },
    %{
      subject: "events.job.application.signal.detected",
      type: :publish,
      description: "Signal detected"
    },
    %{
      subject: "events.job.application.signal.cleared",
      type: :publish,
      description: "Signal cleared"
    },
    %{
      subject: "events.job.application.digest.ready",
      type: :publish,
      description: "Digest ready"
    },
    %{subject: "job.listings.ingest", type: :publish, description: "Listing ingest"},
    %{subject: "events.job.listings.new", type: :publish, description: "New listing found"},
    %{
      subject: "events.job.listing.recommendation_scored",
      type: :publish,
      description: "Listing scored"
    },
    %{
      subject: "events.job.listing.synthesized",
      type: :publish,
      description: "Listing synthesized"
    },
    %{subject: "events.job.listings.rescored", type: :publish, description: "Listings rescored"},
    %{subject: "events.job.resume.created", type: :publish, description: "Resume created"},
    %{
      subject: "events.job.resume.parse.failed",
      type: :publish,
      description: "Resume parse failed"
    },
    %{subject: "events.job.error", type: :publish, description: "Job application error"},
    %{subject: "llm.prompt.submit", type: :publish, description: "LLM prompt submission"},
    %{subject: "gtd.inbox.add", type: :publish, description: "Add to GTD inbox"},
    %{subject: "gtd.task.create", type: :publish, description: "Create GTD task"},
    %{
      subject: "events.job_applications.snapshot",
      type: :publish,
      description: "TUI snapshot event"
    },
    %{subject: "job.listing.get", type: :request_reply, description: "Get listing"},
    %{
      subject: "job.listing.synthesize",
      type: :request_reply,
      description: "Translate a listing into a Sovereign attack plan now"
    },
    %{
      subject: "job.listings.rescore",
      type: :request_reply,
      description: "Score listings against the PARA resumes (fit_score), oldest first"
    },
    %{
      subject: "job.listings.location.backfill",
      type: :request_reply,
      description:
        "Fill location and salary_range on listings ingested before those fields were carried"
    },
    %{
      subject: "job.listings.fit.backfill",
      type: :request_reply,
      description: "Write the fit-voice translation for listings that qualify and lack one"
    },
    %{
      subject: "job.resume.profile",
      type: :request_reply,
      description: "Report the loaded resume profile (skills, families, sources, errors)"
    },
    %{
      subject: "job.listings.recommend",
      type: :request_reply,
      description: "Get recommendations"
    },
    %{subject: "job.resume.list", type: :request_reply, description: "List resumes"},
    %{subject: "job.resume.get", type: :request_reply, description: "Get resume"},
    %{subject: "job.resume.create", type: :request_reply, description: "Create resume"},
    %{subject: "job.resume.update", type: :request_reply, description: "Update resume"},
    %{subject: "job.resume.delete", type: :request_reply, description: "Delete resume"},
    %{subject: "job.resume.import", type: :request_reply, description: "Import resume from file"},
    %{subject: "job.pipeline.query", type: :request_reply, description: "Query pipeline"},
    %{
      subject: "requests.job_applications.snapshot",
      type: :request_reply,
      description: "Get TUI snapshot"
    }
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Route decoded message to appropriate handler based on event type.
  """
  def route_message(message) do
    event = message["event"]

    case event do
      "job.application.create" ->
        BotArmyJobApplications.Handlers.ApplicationHandler.handle_create(message)

      "job.application.command.transition" ->
        BotArmyJobApplications.Handlers.ApplicationHandler.handle_transition(message)

      "job.application.command.rank" ->
        BotArmyJobApplications.Handlers.RankingHandler.handle_rank(message)

      "job.application.command.confirm_signal" ->
        BotArmyJobApplications.Handlers.ApplicationHandler.handle_confirm_signal(message)

      "job.application.command.dismiss_signal" ->
        BotArmyJobApplications.Handlers.ApplicationHandler.handle_dismiss_signal(message)

      "job.application.artifact.request" ->
        BotArmyJobApplications.Handlers.ArtifactHandler.handle_request(message)

      "job.application.artifact.update" ->
        BotArmyJobApplications.Handlers.ArtifactHandler.handle_update(message)

      "job.application.interview_prep.request" ->
        BotArmyJobApplications.Handlers.InterviewPrepHandler.handle_request(message)

      "job.digest.request" ->
        BotArmyJobApplications.Handlers.DigestHandler.handle_request(message)

      "job.email.interview_request" ->
        BotArmyJobApplications.Handlers.EmailSignalHandler.handle_email_signal(message)

      "job.email.phone_screen" ->
        BotArmyJobApplications.Handlers.EmailSignalHandler.handle_email_signal(message)

      "job.email.offer" ->
        BotArmyJobApplications.Handlers.EmailSignalHandler.handle_email_signal(message)

      "job.email.rejection" ->
        BotArmyJobApplications.Handlers.EmailSignalHandler.handle_email_signal(message)

      "job.listings.ingest" ->
        # The handler takes the envelope and unwraps `payload` itself. This used
        # to unwrap first, so the handler's `message["payload"] || %{}` found
        # nothing and every ingest was skipped for a missing company — one of
        # the two reasons `listings` sat at zero rows while ingest "worked".
        BotArmyJobApplications.Handlers.IngestHandler.handle_ingest(message)

      "job.listings.fetch.request" ->
        BotArmyJobApplications.Ingestion.Worker.run_fetch()

      "job.resume.upload" ->
        BotArmyJobApplications.Handlers.ResumeParseHandler.handle_upload(message)

      "llm.completion.job_applications.cover_letter" ->
        BotArmyJobApplications.Handlers.ArtifactHandler.handle_cover_letter_response(message)

      "llm.completion.job_applications.jd_analysis" ->
        BotArmyJobApplications.Handlers.ArtifactHandler.handle_jd_analysis_response(message)

      "llm.completion.job_applications.scoring" ->
        BotArmyJobApplications.Handlers.RecommendationHandler.handle_llm_score_response(message)

      "llm.completion.job_applications.resume_parse" ->
        BotArmyJobApplications.Handlers.ResumeParseHandler.handle_parse_response(message)

      "llm.completion.job_applications.interview_prep" ->
        BotArmyJobApplications.Handlers.InterviewPrepHandler.handle_llm_response(message)

      _ ->
        Logger.debug("Unknown event type: #{event}")
    end
  end

  # Callbacks

  @impl true
  def init(opts) do
    Logger.info("Starting job applications NATS consumer")

    state = %{
      subscriptions: [],
      conn: nil,
      opts: opts
    }

    {:ok, state, {:continue, :connect}}
  end

  # Subjects this bot subscribes to that are not in the registry list above:
  # commands, email signals, LLM completions and the TUI snapshot request.
  @extra_subscriptions [
    "job.application.create",
    "job.application.command.transition",
    "job.application.command.rank",
    "job.application.command.confirm_signal",
    "job.application.command.dismiss_signal",
    "job.application.artifact.request",
    "job.application.artifact.update",
    "job.application.interview_prep.request",
    "job.digest.request",
    "job.email.interview_request",
    "job.email.phone_screen",
    "job.email.offer",
    "job.email.rejection",
    "job.listings.ingest",
    "job.listings.fetch.request",
    "job.listings.recommend",
    "job.listings.location.backfill",
    "job.shortlist.push",
    "job.resume.upload",
    "job.resume.list",
    "job.resume.get",
    "job.resume.create",
    "job.resume.update",
    "job.resume.delete",
    "job.resume.import",
    "events.llm.completion.job_applications.cover_letter",
    "events.llm.completion.job_applications.jd_analysis",
    "events.llm.completion.job_applications.scoring",
    "events.llm.completion.job_applications.resume_parse",
    "events.llm.completion.job_applications.interview_prep",
    "job.pipeline.query",
    "job.application.get",
    "job.application.list",
    "job.listings.list",
    "requests.job_applications.snapshot",
    "commands.job_applications.create",
    "commands.job_applications.update",
    "commands.job_applications.update_status",
    "commands.job_applications.add_note",
    "commands.job_applications.delete"
  ]

  @doc """
  Subjects the registry advertises for this bot.
  """
  def subjects, do: @subjects

  @doc """
  Every subject the consumer subscribes to: the registry list plus the extras.

  Derived, because the two lists were hand-maintained and had already drifted:
  `job.listing.get` was advertised to the registry with no subscription behind
  it, so a health check that probed the door got "no responders" from a bot
  that was up and answering its neighbours.
  """
  def subscriptions_list do
    (Enum.map(@subjects, & &1.subject) ++ @extra_subscriptions) |> Enum.uniq()
  end

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000) do
      {:ok, conn} ->
        BotArmyLibraryRuntime.NATS.Connection.subscribe_to_status()
        Logger.info("Connected to NATS, subscribing to job applications topics")

        subscriptions =
          subscriptions_list()
          |> Enum.map(fn subject ->
            case Gnat.sub(conn, self(), subject) do
              {:ok, sub} ->
                Logger.info("Job applications consumer subscribed to #{subject}")
                sub

              {:error, reason} ->
                Logger.error("Failed to subscribe to #{subject}: #{inspect(reason)}")
                nil
            end
          end)
          |> Enum.filter(&(not is_nil(&1)))

        BotArmyLibraryRuntime.Registry.register("job_applications", @subjects, @version)
        Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
        {:noreply, %{state | subscriptions: subscriptions, conn: conn}}

      {:error, _reason} ->
        Logger.warning("NATS connection not ready, will retry")
        Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:msg, %{topic: "job.pipeline.query", reply_to: reply_to} = _msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply pattern for pipeline info
    response =
      BotArmyLibraryRuntime.NATS.Reply.ok(%{
        status: "ok",
        applications_count: get_applications_count()
      })

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.application.get", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: return application by id for LiveView detail page
    response =
      case Jason.decode(body) do
        {:ok, %{"application_id" => app_id}} when is_binary(app_id) ->
          case application_store().get(tenant_id(), app_id) do
            {:ok, app} ->
              BotArmyLibraryRuntime.NATS.Reply.ok(%{"application" => app})

            {:error, :not_found} ->
              BotArmyLibraryRuntime.NATS.Reply.error("not_found", :not_found)
          end

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error(
            "missing application_id",
            :missing_application_id
          )
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.listings.list", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: one page of the radar feed. `sort_by` (date|company|score)
    # and `min_score` are applied by `Feed`, which orders by whichever number the
    # listing actually has — fit_score for board listings, which is the only one
    # they ever carry.
    {offset, limit, sort_by, min_score} = list_options(body)

    response =
      case listing_store().list(tenant_id()) do
        {:ok, listings} ->
          ordered =
            listings
            |> BotArmyJobApplications.Feed.filter(min_score)
            |> BotArmyJobApplications.Feed.order(sort_by)

          total = length(ordered)
          paginated = ordered |> Enum.drop(offset) |> Enum.take(limit)

          # Remove jd_text from each listing to reduce payload size
          stripped = Enum.map(paginated, fn listing -> Map.delete(listing, "jd_text") end)

          BotArmyLibraryRuntime.NATS.Reply.ok(%{
            "listings" => stripped,
            "total" => total,
            "offset" => offset,
            "limit" => limit,
            "returned" => length(stripped)
          })

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("failed to list listings", :list_failed)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.shortlist.push", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # The radar can rank 2,521 listings and had no way to put any of them in
    # front of the operator: the LLM-score path needs a >= 0.80 match and an LLM
    # round-trip per listing. This door ranks what is already measured and
    # writes `limit` inbox items, marking each `gtd_pushed` so the next call
    # queues new work instead of repeating itself.
    opts = shortlist_options(body)
    tenant = tenant_id()
    user = user_id()
    # A dry run renders the same items and marks nothing, so the door can be
    # looked at before it writes to someone's inbox. Without it, the first
    # exercise of this door is also the first thing it commits.
    dry_run = decoded_payload(body)["dry_run"] == true

    response =
      case listing_store().list(tenant) do
        {:ok, listings} ->
          # `explain/2`, not `rank/2`: a push that answers five names and a push
          # that answers none are the same reply unless the door says how many
          # were measured and which filter took the rest. The radar has 3,588
          # listings and a default floor that matches zero of them, so "no work
          # today" has to be distinguishable from "nothing was measured".
          report = BotArmyJobApplications.Shortlist.explain(listings, opts)
          ranked = report.ranked

          pushed =
            Enum.map(ranked, fn %{listing: listing, position: position, rank: rank, where: where} ->
              # Only the write is skipped in a dry run; the item is still
              # rendered, because the point of a preview is the line a human
              # will read, not a count of it.
              unless dry_run do
                # `gtd.task.create`, not `gtd.inbox.add`: the shortlist knows the
                # company, role, pay, place and URL, so nothing is left for GTD's
                # LLM parse to decide — and one event is one task.
                BotArmyJobApplications.NATS.Publisher.publish(
                  BotArmyJobApplications.Shortlist.task_event(listing, tenant, user)
                )

                listing_store().update(tenant, listing["id"], %{"gtd_pushed" => true})
              end

              %{
                "position" => position,
                "rank" => rank,
                "where" => Atom.to_string(where),
                "listing_id" => listing["id"],
                "company" => listing["company"],
                "role" => listing["role_title"],
                "fit_score" => listing["fit_score"],
                "salary_range" => listing["salary_range"],
                "item" => BotArmyJobApplications.Shortlist.item_text(listing)
              }
            end)

          Logger.info(
            "Shortlist pushed #{length(pushed)} of #{report.considered} listing(s) " <>
              "(eligible #{report.eligible}, unmeasured #{report.unmeasured}, " <>
              "below min_fit #{report.below_min_fit}, elsewhere #{report.elsewhere}, " <>
              "already pushed #{report.already_pushed})"
          )

          BotArmyLibraryRuntime.NATS.Reply.ok(%{
            "pushed" => pushed,
            "count" => length(pushed),
            "considered" => report.considered,
            "eligible" => report.eligible,
            "unmeasured" => report.unmeasured,
            "below_min_fit" => report.below_min_fit,
            "elsewhere" => report.elsewhere,
            "already_pushed" => report.already_pushed,
            "min_fit" => report.min_fit,
            "include_anywhere" => Keyword.get(opts, :include_anywhere, false),
            "dry_run" => dry_run
          })

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("failed to list listings", :list_failed)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.listings.location.backfill", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # A listing ingested before a field was carried cannot be repaired by
    # re-ingesting it: the dedup hash makes it a duplicate and the ingest path
    # writes nothing. This door re-reads the boards and fills the empty fields
    # on the rows that already exist.
    opts = body |> decoded_payload() |> location_backfill_options()

    Task.start(fn ->
      case BotArmyJobApplications.Ingestion.Backfill.backfill(opts) do
        {:ok, totals} -> Logger.info("Location backfill finished: #{inspect(totals)}")
        other -> Logger.warning("Location backfill did not finish: #{inspect(other)}")
      end
    end)

    response =
      BotArmyLibraryRuntime.NATS.Reply.ok(%{
        "status" => "started",
        "sources" => Keyword.get(opts, :sources),
        "dry_run" => Keyword.get(opts, :dry_run, false),
        "tenant_id" => Keyword.get(opts, :tenant_id)
      })

    if state.conn, do: Gnat.pub(state.conn, reply_to, response)
    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.listings.fit.backfill", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    {limit, force} = rescore_options(body)
    tenant = tenant_id()

    # Runs in a task: a qualifying listing takes seconds to translate, and the caller
    # gets the count of what was started, not a wait for every one.
    Task.start(fn ->
      count = RecommendationHandler.fit_backfill(tenant, limit, force)
      Logger.info("Fit backfill finished: #{count} listing(s) translated")
    end)

    response =
      BotArmyLibraryRuntime.NATS.Reply.ok(%{
        "status" => "started",
        "tenant_id" => tenant,
        "limit" => limit,
        "force" => force
      })

    if state.conn, do: Gnat.pub(state.conn, reply_to, response)
    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.listings.rescore", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    {limit, force} = rescore_options(body)

    response =
      case BotArmyJobApplications.Scoring.profile() do
        {:ok, profile} ->
          Logger.info(
            "Listing rescore started: #{length(profile.skills)} skills, " <>
              "sources #{Enum.join(profile.sources, ", ")}"
          )

          Task.start(fn -> rescore_until_done(profile, limit, force) end)

          BotArmyLibraryRuntime.NATS.Reply.ok(%{
            "status" => "started",
            "skills" => length(profile.skills),
            "families" => profile.families,
            "sources" => profile.sources,
            "threshold" => BotArmyJobApplications.Scoring.threshold()
          })

        {:error, reason} ->
          BotArmyLibraryRuntime.NATS.Reply.error(
            "no_resume_profile: #{inspect(reason)}",
            :no_resume_profile
          )
      end

    if state.conn, do: Gnat.pub(state.conn, reply_to, response)
    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.resume.profile", reply_to: reply_to} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    response =
      BotArmyJobApplications.Scoring.ResumeProfile.status()
      |> BotArmyLibraryRuntime.NATS.Reply.ok()

    if state.conn, do: Gnat.pub(state.conn, reply_to, response)
    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.listing.get", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: return full listing details (including jd_text) by ID
    response =
      case Jason.decode(body) do
        {:ok, %{"listing_id" => listing_id}} when is_binary(listing_id) ->
          case listing_store().get(tenant_id(), listing_id) do
            {:ok, listing} ->
              BotArmyLibraryRuntime.NATS.Reply.ok(%{"listing" => listing})

            {:error, :not_found} ->
              BotArmyLibraryRuntime.NATS.Reply.error("listing_not_found", :not_found)
          end

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("missing_listing_id", :missing_listing_id)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.listing.synthesize", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: run the Sovereign translation for one listing now.
    #
    # Replies immediately with `status: "started"` and does the LLM call in a
    # task, because the prompt takes ~3-60 s on the local provider and a caller
    # holding a 10 s request budget would always time out. The result arrives on
    # `events.job.listing.synthesized` and is readable from `job.listing.get`.
    response =
      with {:ok, payload} <- decode_body(body),
           {:ok, listing_id} when is_binary(listing_id) <- {:ok, payload["listing_id"]},
           {:ok, listing} <- listing_store().get(tenant_id(), listing_id) do
        case RecommendationHandler.synthesis_plan(listing, payload["force"] == true) do
          {:already_synthesized, synthesized_at} ->
            BotArmyLibraryRuntime.NATS.Reply.ok(%{
              "listing_id" => listing_id,
              "status" => "already_synthesized",
              "synthesized_at" => synthesized_at,
              "listing" => listing
            })

          :start ->
            tenant_id = tenant_id()

            Task.start(fn ->
              case RecommendationHandler.synthesize_listing(listing, tenant_id) do
                {:ok, _translation} -> :ok
                {:error, _reason} -> :ok
              end
            end)

            BotArmyLibraryRuntime.NATS.Reply.ok(%{
              "listing_id" => listing_id,
              "status" => "started"
            })
        end
      else
        {:error, :not_found} ->
          BotArmyLibraryRuntime.NATS.Reply.error("listing_not_found", :not_found)

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error(
            ~s|job.listing.synthesize expects {"listing_id": "<uuid>"}|,
            :missing_listing_id
          )
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  defp decode_body(body) do
    case Jason.decode(body) do
      {:ok, %{}} = ok -> ok
      _ -> {:error, :invalid_body}
    end
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.listings.recommend", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: recommendations request (tag-scored immediately, LLM enrichment async)
    # TUI sends empty payload, so just call the handler directly
    case Jason.decode(body) do
      {:ok, _payload} ->
        # Call handler with empty payload - no decoding needed
        BotArmyJobApplications.Handlers.RecommendationHandler.handle_recommend(
          %{},
          reply_to,
          state.conn
        )

      {:error, _} ->
        response = BotArmyLibraryRuntime.NATS.Reply.error("invalid_json", :decode_error)
        if state.conn, do: Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: "job.application.list", reply_to: reply_to} = _msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: return list of applications for LiveView
    response =
      case application_store().list(tenant_id()) do
        {:ok, applications} ->
          BotArmyLibraryRuntime.NATS.Reply.ok(%{"applications" => applications})

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("failed to list applications", :list_failed)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg,
         %{topic: "requests.job_applications.snapshot", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: TUI snapshot format for job-applications-tui
    message = if is_binary(body), do: Jason.decode!(body), else: %{}
    %{tenant_id: tenant_id} = BotArmyLibraryCore.Tenant.extract_context(message)
    snapshot = BotArmyJobApplications.Handlers.TuiCommandHandler.get_snapshot(tenant_id)
    response = BotArmyLibraryRuntime.NATS.Reply.ok(snapshot)

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: "commands.job_applications.create", body: body} = _msg}, state) do
    case Jason.decode(body) do
      {:ok, payload} -> BotArmyJobApplications.Handlers.TuiCommandHandler.handle_create(payload)
      {:error, _} -> Logger.warning("TUI create: invalid JSON")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: "commands.job_applications.update", body: body} = _msg}, state) do
    case Jason.decode(body) do
      {:ok, payload} -> BotArmyJobApplications.Handlers.TuiCommandHandler.handle_update(payload)
      {:error, _} -> Logger.warning("TUI update: invalid JSON")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "commands.job_applications.update_status", body: body} = _msg},
        state
      ) do
    case Jason.decode(body) do
      {:ok, payload} ->
        BotArmyJobApplications.Handlers.TuiCommandHandler.handle_update_status(payload)

      {:error, _} ->
        Logger.warning("TUI update_status: invalid JSON")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: "commands.job_applications.delete", body: body} = _msg}, state) do
    case Jason.decode(body) do
      {:ok, payload} -> BotArmyJobApplications.Handlers.TuiCommandHandler.handle_delete(payload)
      {:error, _} -> Logger.warning("TUI delete: invalid JSON")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "commands.job_applications.add_note", body: body} = _msg},
        state
      ) do
    case Jason.decode(body) do
      {:ok, payload} -> BotArmyJobApplications.Handlers.TuiCommandHandler.handle_add_note(payload)
      {:error, _} -> Logger.warning("TUI add_note: invalid JSON")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, %{topic: "job.resume.list", reply_to: reply_to} = _msg}, state)
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: return list of resumes for surface
    response =
      case resume_store().list(tenant_id()) do
        {:ok, resumes} -> BotArmyLibraryRuntime.NATS.Reply.ok(%{"resumes" => resumes})
        _ -> BotArmyLibraryRuntime.NATS.Reply.error("failed to list resumes", :list_failed)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.resume.get", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: return resume by id for surface detail view
    response =
      case Jason.decode(body) do
        {:ok, %{"resume_id" => resume_id}} when is_binary(resume_id) ->
          case resume_store().get(tenant_id(), resume_id) do
            {:ok, resume} ->
              BotArmyLibraryRuntime.NATS.Reply.ok(%{"resume" => resume})

            {:error, :not_found} ->
              BotArmyLibraryRuntime.NATS.Reply.error("not_found", :not_found)
          end

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("missing resume_id", :missing_resume_id)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.resume.create", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: create resume from TUI structured payload
    response =
      case Jason.decode(body) do
        {:ok, payload} when is_map(payload) ->
          result = BotArmyJobApplications.Handlers.ResumeTuiHandler.handle_create(payload)

          if result["ok"] == true do
            BotArmyLibraryRuntime.NATS.Reply.ok(Map.delete(result, "ok"))
          else
            BotArmyLibraryRuntime.NATS.Reply.error(
              result["error"] || "create failed",
              :create_failed
            )
          end

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("invalid_json", :decode_error)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.resume.import", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    Logger.info("[CONSUMER] Matched job.resume.import handler")
    # Request/reply: import resume from file with automatic text extraction and parsing
    response =
      case Jason.decode(body) do
        {:ok, payload} when is_map(payload) ->
          result =
            BotArmyJobApplications.Handlers.ResumeImportHandler.handle_import(payload, state.conn)

          if result["ok"] == true do
            BotArmyLibraryRuntime.NATS.Reply.ok(Map.delete(result, "ok"))
          else
            BotArmyLibraryRuntime.NATS.Reply.error(
              result["error"] || "import failed",
              :import_failed
            )
          end

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("invalid_json", :decode_error)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.resume.update", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: update resume from TUI structured payload
    response =
      case Jason.decode(body) do
        {:ok, payload} when is_map(payload) ->
          result = BotArmyJobApplications.Handlers.ResumeTuiHandler.handle_update(payload)

          # If update succeeded, re-score all listings with new preferences
          if result["ok"] == true do
            BotArmyJobApplications.Handlers.RecommendationHandler.rescore_all()
            BotArmyLibraryRuntime.NATS.Reply.ok(Map.delete(result, "ok"))
          else
            BotArmyLibraryRuntime.NATS.Reply.error(
              result["error"] || "update failed",
              :update_failed
            )
          end

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("invalid_json", :decode_error)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(
        {:msg, %{topic: "job.resume.delete", reply_to: reply_to, body: body} = _msg},
        state
      )
      when is_binary(reply_to) and reply_to != "" do
    # Request/reply: delete resume
    response =
      case Jason.decode(body) do
        {:ok, payload} when is_map(payload) ->
          result = BotArmyJobApplications.Handlers.ResumeTuiHandler.handle_delete(payload)

          if result["ok"] == true do
            BotArmyLibraryRuntime.NATS.Reply.ok(Map.delete(result, "ok"))
          else
            BotArmyLibraryRuntime.NATS.Reply.error(
              result["error"] || "delete failed",
              :delete_failed
            )
          end

        _ ->
          BotArmyLibraryRuntime.NATS.Reply.error("invalid_json", :decode_error)
      end

    if state.conn do
      Gnat.pub(state.conn, reply_to, response)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    if String.starts_with?(msg.topic, "job.resume") do
      Logger.info("[CONSUMER CATCHALL] Received job.resume message on subject: #{msg.topic}")
    end

    BotArmyLibraryRuntime.Tracing.with_consumer_span(msg.topic, Map.get(msg, :headers, []), fn ->
      Logger.debug("Received NATS message on subject: #{msg.topic}")

      case BotArmyLibraryCore.NATS.Decoder.decode(msg.body) do
        {:ok, decoded_message} ->
          route_message(decoded_message)

        {:error, reason} ->
          Logger.warning("Failed to decode message from #{msg.topic}: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("Disconnected from NATS, will attempt to reconnect")
    Process.send_after(self(), :reconnect, @reconnect_delay_ms)
    {:noreply, %{state | subscriptions: [], conn: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("Connected to NATS, re-subscribing")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:reconnect, state) do
    Logger.info("Attempting to reconnect to NATS")
    {:noreply, state, {:continue, :connect}}
  end

  defp get_applications_count do
    case BotArmyJobApplications.Repo.aggregate(BotArmyJobApplications.Schemas.Application, :count) do
      count when is_integer(count) -> count
      _ -> 0
    end
  rescue
    _ -> 0
  end

  defp application_store do
    Application.get_env(
      :bot_army_job_applications,
      :application_store,
      BotArmyJobApplications.ApplicationStore
    )
  end

  defp listing_store do
    Application.get_env(
      :bot_army_job_applications,
      :listing_store,
      BotArmyJobApplications.ListingStore
    )
  end

  defp rescore_options(body) do
    case Jason.decode(body) do
      {:ok, payload} when is_map(payload) ->
        limit =
          case payload["limit"] do
            n when is_integer(n) and n > 0 -> min(n, 1_000)
            _ -> 200
          end

        {limit, payload["force"] == true}

      _ ->
        {200, false}
    end
  end

  # Paged so the store is never blocked for the length of a 2500-row backfill,
  # and `force` applies to the first page only: after a forced pass every row
  # has a score, and continuing to force would loop forever re-scoring the
  # first page.
  defp rescore_until_done(profile, limit, force) do
    case listing_store().rescore_chunk(profile, limit, force) do
      {:ok, %{scored: scored, remaining: remaining}} ->
        Logger.info("Listing rescore: #{scored} scored this page, #{remaining} left")

        if remaining > 0 and scored > 0 do
          rescore_until_done(profile, limit, false)
        else
          publish_rescored(scored, remaining)
        end

      other ->
        Logger.error("Listing rescore stopped: #{inspect(other)}")
    end
  end

  defp publish_rescored(_scored, 0) do
    BotArmyJobApplications.NATS.Publisher.publish(%{
      "event" => "job.listings.rescored",
      "event_id" => UUID.uuid4() |> to_string(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_job_applications",
      "source_node" => node() |> Atom.to_string(),
      "triggered_by" => "job_bot",
      "schema_version" => "1.0",
      "payload" => %{
        "status" => "complete",
        "threshold" => BotArmyJobApplications.Scoring.threshold()
      }
    })
  end

  defp publish_rescored(scored, remaining) do
    Logger.warning("Listing rescore stalled: #{scored} scored, #{remaining} still unscored")
  end

  defp resume_store do
    Application.get_env(
      :bot_army_job_applications,
      :resume_store,
      BotArmyJobApplications.ResumeStore
    )
  end

  defp tenant_id,
    do: System.get_env("BOT_ARMY_TENANT_ID", "00000000-0000-0000-0000-000000000001")

  defp user_id,
    do: System.get_env("BOT_ARMY_USER_ID", "00000000-0000-0000-0000-000000000001")

  # Accept the same body twice: a bare options map and a full envelope. An
  # operator typing `make ...` sends one, a script sends the other, and a door
  # that only reads one of them answers "all defaults" to half its callers.
  defp shortlist_options(body) do
    payload = decoded_payload(body)

    # 4.0, not the translation threshold of 7: on 2026-12-14 no listing scored
    # both >= 7 and somewhere a Denver candidate can work, so the higher floor
    # matched zero of 3,588. Seven is the bar for spending an LLM call on a
    # translation; a queue for a human can carry a 4 with its reasons attached.
    min_fit =
      case payload["min_fit"] do
        n when is_number(n) -> n / 1
        _ -> 4.0
      end

    limit =
      case payload["limit"] do
        n when is_integer(n) and n > 0 -> n
        _ -> 5
      end

    [
      limit: limit,
      min_fit: min_fit,
      include_anywhere: payload["include_anywhere"] == true,
      force: payload["force"] == true
    ]
  end

  @doc """
  The paging options of one `job.listings.list` request.

  Public and pure because the shape of the request was the bug: the door read
  `offset` from the envelope's top level, so a caller sending the fleet envelope
  got page one on every call while the reply still said `total: 3588`. A radar
  read that cannot page cannot be checked against a listing it should contain.
  """
  def list_options(body) do
    case decoded_payload(body) do
      payload when is_map(payload) ->
        off =
          case payload["offset"] do
            o when is_integer(o) -> max(0, o)
            _ -> 0
          end

        take =
          case payload["limit"] do
            n when is_integer(n) and n > 0 ->
              min(n, BotArmyJobApplications.Feed.max_limit())

            _ ->
              BotArmyJobApplications.Feed.max_limit()
          end

        sort =
          case payload["sort_by"] do
            s when is_binary(s) -> s
            _ -> "date"
          end

        floor =
          case payload["min_score"] do
            n when is_number(n) -> n
            _ -> nil
          end

        {off, take, sort, floor}

      _ ->
        {0, BotArmyJobApplications.Feed.max_limit(), "date", nil}
    end
  end

  defp decoded_payload(body) do
    case Jason.decode(body) do
      {:ok, %{"payload" => %{} = inner}} -> inner
      {:ok, %{} = flat} -> flat
      _ -> %{}
    end
  end

  defp location_backfill_options(payload) do
    sources =
      case payload["sources"] do
        list when is_list(list) and list != [] -> Enum.filter(list, &is_binary/1)
        single when is_binary(single) -> [single]
        _ -> ["greenhouse", "lever", "ashby"]
      end

    [
      sources: sources,
      dry_run: payload["dry_run"] == true,
      tenant_id: tenant_id()
    ]
  end

  @impl true
  def handle_info(:registry_heartbeat, state) do
    if state.subscriptions != [] do
      BotArmyLibraryRuntime.Registry.register("job_applications", @subjects, @version)
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    end

    {:noreply, state}
  end
end
