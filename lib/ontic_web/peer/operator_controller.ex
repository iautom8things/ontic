defmodule OnticWeb.Peer.OperatorController do
  @moduledoc """
  The owner's decisions sent from another of their machines
  (ontic.attention.remote_approvals), on the agent endpoint behind
  `OnticWeb.Peer.PeerAuth` with the operator scope only: an agent's peer
  key gets 403.

  `POST /peer/v1/operator/approvals/:kind/:id` takes one decision on the
  Waiting on you row `id` of `kind` here, through the same public calls
  Home's taps make, with the ledger actor `{:owner, "peer:<name>"}`. The
  body carries `idempotency_key`, `decision`, and as the decision needs
  them `answers` (a question's), `choice` (one of a decision ask's options),
  `run_now` (a proposed command's), `scope` (`once` or `session`), `note`, `confirm` (the short name a
  production command asks for), `digest`, `card` and `domain` (a board
  proposal's).

  Every decision but Deny carries the `digest` of the detail the owner saw
  (`detail/1`, which the snapshot sends with each waiting item). A row
  whose detail changed since answers 409, so nothing runs on a rendering
  they did not see.

  A flagged ticket takes `remove_flag` and `ask_question`
  (ontic.attention.flagged_list). The rows Home settles rather than decides take
  `mark_handled` (a quota-ended turn, and a ticket from an older release, through
  `Ontic.Attention.ack/2`), `settle` (a note, a conflict or an agent's
  change, through `Ontic.Attention.settle/2`) and `restore` (an agent's
  change, through `Ontic.Attention.agent_change/3`)
  (ontic.attention.remote_home_actions). A change takes `restart` while a chat of its agent
  runs an older version, and a digest `confirm` while it has routine facts; both leave the
  row waiting. Skip, Thumbs up, Confirm and Keep the change name their
  `change` in the answer, and `undo` with it takes it back (ontic.attention.remote_undo).

  A repeated `idempotency_key` answers what the first request answered,
  from `Ontic.Fleet.Store`'s 10-minute cache, and runs nothing again. Past
  the cache, a row already decided answers 200 with outcome `already`, so
  a retry never decides twice. A card decision needs this machine's mcpd
  connected (the snapshot's `capabilities.mcpd_cards`).

  `POST /peer/v1/operator/workers/{start,stop,start_now,retry}` run
  the owner's worker actions here (ontic.workers.remote_operator) through
  `Ontic.Workers` with the same actor, so a start goes through
  `Ontic.Runtime.start_session/2` and this machine's logins, cap and
  one-worker rule. A start takes `ticket_ref`, or a brief (`mode` prompt,
  `prompt`, `repo`, `project`, `title`, `name`), with `harness`, `model`,
  `profile`, `effort` (ontic.workers.effort), `target` and `anyway` (past the
  cross-host duplicate check). With `place` (auto or spread) nobody named this machine, and
  the answer has an `admission` as an agent's start has
  (ontic.workers.admission); `start_id` is the asking machine's own id for the
  start (ontic.workers.start_once). A Retry that names no pair runs on the pair this
  machine's own Retry offers first (`OnticWeb.ThreadLive.Thread.retry/2`),
  never the one that ended, and its answer names it as `pair`. Each
  answers `Ontic.Workers`'s answer, or 422 with its words.

  `POST /peer/v1/operator/updates` asks this machine's updater for one of the
  owner's actions (ontic.web.shell.req.linked_updates): `ask` names it,
  `commit` the build an `approve` is about, and `hours` how long a `pause`
  lasts, 0 until `resume`.

  `GET /peer/v1/operator/projects` says whether a project of the asking machine
  (`repo` or none, `slug`, `name`, `domain`) is here, can be set up here or
  cannot, and `POST` sets it up with its lead and the board its repository has
  (`Ontic.Projects.Setup`, ontic.agents.project_setup). Both read and make only
  what sits in a domain the calling machine's key serves.
  `POST /peer/v1/operator/projects/lead` names the project the same way. With `take`
  true this machine becomes its lead, else it learns the `pin` that is sent
  (`Ontic.Projects.LeadPin`, ontic.agents.lead_pin). It answers the pin it has then.

  GET /peer/v1/operator/threads lists the default chat and projects
  available to this peer. POST takes an optional project slug and returns
  the new thread's slug and path. Both accept a comma-separated domains
  filter that can only narrow the operator key's grant.

  The thread routes open the owner's threads here from another machine
  (ontic.web.threads.req.remote_thread), by the slug `/chat/:slug` takes:
  `GET /peer/v1/operator/threads/:slug` reads a page of at most `limit`
  entries (50, never over 200) before `before`, the cursor a page
  answered (`OnticWeb.ThreadLive.Remote.page/2`), or the page around the owner's turn `turn`
  or the one after `after` (ontic.web.threads.req.linked_part). `GET
  .../:slug/stream` sends server-sent events: `page`, the newest page,
  first; then `entries` with each entry the session adds or changes and
  what the work row says, `status` with the session's state and mode,
  `usage` with the quota numbers of the thread's login
  (`OnticWeb.ThreadLive.RemoteUsage`),
  `unsaid`, `thread` after a permission or harness change, and a comment
  heartbeat every 15 s. `POST .../send` (`text`, `message_id`, and `picture` with its `name` and base64 `png` when they drew one) delivers
  their message, starting the thread's session as their first message here
  would; `.../stop` stops the running turn, `.../permission`
  (`permission`, run_free or ask) saves Run free as their pick here would
  and applies it to the live session, `.../switch` (`pick`,
  harness:profile:model, or `effort`) saves a model switch the way their pick
  here would, after a running turn, `.../lead` makes the thread its project's lead
  (ontic.agents.lead_chat), and `.../end` ends the session. `.../act/:act`
  runs one of `OnticWeb.ThreadLive.Act`'s and answers the thread's record, or 404 with
  no words for an act this machine does not know. The
  ledger names them `{:owner, "peer:<name>"}`.
  """
  use OnticWeb, :controller

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ontic.{
    Attachments,
    Attention,
    Handover,
    Holds,
    Ledger,
    Pending,
    Repo,
    Schedules,
    Sources,
    Watches,
    Workers
  }

  alias Ontic.Attention.{LeftWaiting, Row}
  alias Ontic.CommandRoutines
  alias Ontic.CommandRoutines.{Environment, Run}
  alias Ontic.Evals.Sweeps
  alias Ontic.Fleet.{Manager, Remote, Store}
  alias Ontic.Holds.{About, Draft, Hold}
  alias Ontic.Jobs.WatchReaper
  alias Ontic.Mcpd.{Cards, Poller}
  alias Ontic.Terminals
  alias Ontic.Projects.{Lead, LeadPin, Project, Setup, Shared}
  alias Ontic.PrWatcher
  alias Ontic.Swarms
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Workers.{Admission, Commitment, OwnerInstruction, Proposal, Tickets}
  alias Ontic.Agents
  alias Ontic.Agents.Presence
  alias Ontic.Runtime
  alias Ontic.Runtime.Inbox
  alias Ontic.Threads.{Provenance, Tree}
  alias Ontic.Updates.{Everywhere, Machine, Updater, Wish}
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.DiffDrawer
  alias OnticWeb.FactComponents
  alias OnticWeb.ObjectComponents
  alias OnticWeb.Peer.{Body, PeerAuth, Piece, ReadController, Scope, ScribeNote, ShownFiles}
  alias OnticWeb.ThreadLive.{Act, Answered, Delivery, Entries, Home, Info, Lineage, TurnEnd}
  alias OnticWeb.ThreadLive.Remote, as: RemoteThread
  alias OnticWeb.ThreadLive.SideChat, as: SideChatLive
  alias OnticWeb.ThreadLive.{RemoteActivity, RemoteCouncil, RemoteHolds, RemoteLines, RemoteMove}
  alias OnticWeb.ThreadLive.{RemoteDiff, RemoteHealth, RemoteSwarm, RemoteTabs, RemoteUsage}
  alias OnticWeb.ThreadLive.Thread
  alias OnticWeb.ThreadLive.Usage, as: ThreadUsage
  alias OnticWeb.{PullPrices, UpdateComponents, WorkerCards}

  # agent-usage keeps its own answer for 15 minutes.
  @usage_ms to_timeout(minute: 5)
  @swarms_ms 500

  # How long a line of thinking stands before the next one goes out.
  @thought_ms 1_000

  # What a peer's object draws of a hold's payload: an ask's call and
  # offers, a held command and where it runs, a cross-domain message, a
  # field change and a question's prompts.
  @payload_keys ~w(offers own_server soft_limit crosses_project command input cwd terminal terminal_title sender target owner_target sender_domain target_domain text
                   field to table body kind questions about summary description comment)

  # Everything a draft sends, so its card shows the same as on this machine.
  @draft_keys ~w(kind to to_label thread_ts body summary description comment issue_type transition
                 parent_key assignee reason labels components fields)

  @decision_keys ~w(topic question options recommendation impact about project_slug
                    ticket)
  @routine_keys ~w(runs name reason prompt cron cadence delivery agent_id agent_name script folder
                   environment instruction time_limit_minutes retries retry_minutes unscreened)

  # What a peer's object draws of an mcpd card, with mcpd's digest of it.
  @card_keys ~w(id digest risk short_name label reason body editor mount tool target
                target_label title)

  def approve(conn, %{"kind" => kind, "id" => id} = params) do
    peer = conn.assigns.peer_name
    idem = {:operator, peer, params["idempotency_key"]}

    case params["idempotency_key"] && Store.idem_get(idem) do
      {status, body} ->
        reply(conn, status, body)

      nil ->
        {status, body} =
          ScribeNote.refusal(id, conn.assigns[:peer_domains] || []) ||
            unmanaged(conn, kind) ||
            decide(peer, kind, id, params, opened?(conn))

        if params["idempotency_key"] && status == 200, do: Store.idem_put(idem, {status, body})
        reply(conn, status, body)
    end
  end

  # Only a link that manages this machine approves its updates (ontic.access.req.manages_machine).
  defp unmanaged(conn, "update_approval") do
    if not Scope.manages?(conn),
      do: {403, %{error: "Approve updates on #{Ontic.Instances.name()}."}}
  end

  defp unmanaged(_conn, _kind), do: nil

  defp reply(conn, status, body), do: conn |> put_status(status) |> json(body)

  ## Workers

  @run ~w(harness model profile effort target board board_key)
  # How much of a failed routine's error a snapshot carries.
  @error 1_000
  @brief ~w(repo project title name)

  def start_worker(conn, params) do
    place = text(params["place"])

    if place in [nil | Admission.places()],
      do: start_worker(conn, params, place),
      else: worker_reply(conn, {:error, "This Ontic does not know the place #{place}."})
  end

  defp start_worker(conn, params, place) do
    caller = operator(conn)

    run =
      for(key <- @run, do: {String.to_existing_atom(key), text(params[key])}) ++
        [
          anyway: params["anyway"] in [true, "true"],
          place: place,
          start_id: start_id(params),
          preview_board: conn.assigns[:ticket_board]
        ]

    case {params["mode"], text(params["ticket_ref"]), text(params["prompt"])} do
      {mode, ref, nil} when mode in [nil, "ticket"] and is_binary(ref) ->
        if (Map.has_key?(params, "board") or Map.has_key?(params, "board_key")) and
             (is_nil(run[:board]) or is_nil(run[:board_key])) do
          worker_reply(conn, {:error, "Select a board and verify its key before starting."})
        else
          worker_reply(conn, Workers.start(caller, ref, run))
        end

      {mode, nil, prompt} when mode in [nil, "prompt"] and is_binary(prompt) ->
        brief = for key <- @brief, do: {String.to_existing_atom(key), text(params[key])}
        worker_reply(conn, Workers.start_brief(caller, prompt, run ++ brief))

      _other ->
        worker_reply(conn, {:error, "Name a bw ticket or write a brief."})
    end
  end

  defp start_id(params) do
    case Ontic.UUID.cast_text(params["start_id"]) do
      {:ok, id} -> id
      _none -> nil
    end
  end

  def stop_worker(conn, params) do
    with {:ok, ref} <- ref(conn, params),
         do: worker_reply(conn, Workers.stop(operator(conn), ref))
  end

  # Never ends a live session or a queue entry, unlike a stop.
  def dismiss_worker(conn, params) do
    with {:ok, ref} <- ref(conn, params),
         do: worker_reply(conn, Workers.dismiss(operator(conn), ref))
  end

  def start_now(conn, params) do
    with {:ok, ref} <- ref(conn, params),
         do: worker_reply(conn, Workers.start_now(operator(conn).actor, ref))
  end

  def retry_worker(conn, params) do
    with {:ok, ref} <- ref(conn, params) do
      # The session the sender's row was stuck on; an older release sends none.
      stuck = text(params["session_id"]) || true

      case {text(params["harness"]), text(params["profile"])} do
        {nil, nil} ->
          worker_reply(
            conn,
            WorkerCards.retry_elsewhere(operator(conn), ref, stuck, Scope.one(conn))
          )

        {harness, profile} ->
          run = [harness: harness, profile: profile, stuck: stuck]

          if login_shown?(Scope.one(conn), harness, profile),
            do: worker_reply(conn, Workers.retry(operator(conn), ref, run)),
            else: worker_reply(conn, {:error, "This link has no such login here."})
      end
    end
  end

  # A link with one domain names a login of the other one no more than it reads it. It names both
  # parts, since a missing one would come from the settings here.
  defp login_shown?(nil, _harness, _profile), do: true

  defp login_shown?(one, harness, profile) do
    harness = Enum.find(Ontic.Instances.enabled_harnesses(), &(to_string(&1) == harness))
    harness != nil and profile != nil and Ontic.Domains.shown?(one, {harness, profile})
  end

  # The owner on the machine that sent the request, with no local session.
  defp operator(conn),
    do: %{
      actor: {:owner, "peer:" <> conn.assigns.peer_name},
      agent_id: nil,
      session_id: nil,
      # The one opened to the link that a start is in (`Scope`).
      project: conn.assigns[:project]
    }

  defp ref(conn, params) do
    case text(params["ticket_ref"]) do
      nil -> worker_reply(conn, {:error, "Name the worker's ticket."})
      ref -> {:ok, ref}
    end
  end

  defp worker_reply(conn, {:ok, answer}), do: json(conn, answer)
  defp worker_reply(conn, {:error, message}), do: reply(conn, 422, %{error: message})

  defp text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp text(_value), do: nil

  ## PR Watches

  def pr_watch_check_now(conn, %{"watch_id" => watch_id}) when is_binary(watch_id) do
    with {:ok, watch} <- fetch_peer_pr_watch(conn, watch_id) do
      case PrWatcher.check_now_watch(watch.id) do
        :ok ->
          json(conn, %{"status" => "queued", "watch_id" => watch.id})

        {:error, :not_active} ->
          reply(conn, 410, %{error: "That pull request watch is no longer active."})

        {:error, :no_account} ->
          reply(conn, 422, %{error: "No GitHub account is set for that domain."})

        {:error, reason} ->
          reply(conn, 422, %{error: Ontic.Reason.words(reason, "A PR check")})
      end
    end
  end

  def pr_watch_check_now(conn, _params),
    do: reply(conn, 422, %{error: "Name the pull request watch to check."})

  def pr_watch_stop(conn, %{"watch_id" => watch_id}) when is_binary(watch_id) do
    with {:ok, watch} <- fetch_peer_pr_watch(conn, watch_id) do
      case PrWatcher.stop(watch.id) do
        {:ok, stopped} ->
          json(conn, %{"status" => "stopped", "watch_id" => stopped.id})

        {:error, :not_found} ->
          reply(conn, 410, %{error: "That pull request watch is already gone."})

        {:error, reason} ->
          reply(conn, 422, %{error: Ontic.Reason.words(reason, "Ending a PR watch")})
      end
    end
  end

  def pr_watch_stop(conn, _params),
    do: reply(conn, 422, %{error: "Name the pull request watch to stop."})

  # Watch PR on the card of a worker names no repository: the worker's own is the one.
  def pr_watch_start(conn, %{"target_kind" => "worker", "target_ref" => ref} = params)
      when is_binary(ref) and not is_map_key(params, "repo") do
    case PrWatcher.watch_worker(ref) do
      {:ok, watch} -> json(conn, watching(watch))
      {:error, message} -> reply(conn, 422, %{error: message})
    end
  end

  def pr_watch_start(conn, params) do
    repo = text(params["repo"])
    number = parse_positive_int(params["number"])
    wake_on = if is_list(params["wake_on"]), do: Enum.filter(params["wake_on"], &is_binary/1)

    with {:ok, target} <- parse_pr_target(params["target_kind"], params["target_ref"]),
         true <- is_binary(repo),
         {:ok, slug, _url_number} <- PrWatcher.parse_repo(repo),
         :ok <- watched_repo(conn, slug),
         {:ok, watch} <- PrWatcher.watch_for_target(target, repo, number, wake_on) do
      json(conn, watching(watch))
    else
      %Plug.Conn{} = halted ->
        halted

      false ->
        reply(conn, 422, %{error: "Name a GitHub pull request or repository."})

      :error ->
        reply(conn, 422, %{error: "Name a GitHub pull request or repository."})

      {:error, message} when is_binary(message) ->
        reply(conn, 422, %{error: message})

      {:error, _reason} ->
        reply(conn, 422, %{error: "Could not start watching that pull request."})
    end
  end

  # A thread or worker of an opened project watches a repository of an opened project alone.
  defp watched_repo(%{assigns: %{opened: true}} = conn, slug) do
    if slug in Scope.opened_repos(Scope.wide_reach(conn)),
      do: :ok,
      else: reply(conn, 403, %{error: "This pull request watch is outside your allowed domains."})
  end

  defp watched_repo(conn, slug), do: check_peer_domain(conn, PrWatcher.repo_domain(slug))

  defp fetch_peer_pr_watch(conn, watch_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(watch_id),
         %PrWatch{} = watch <- Repo.get(PrWatch, uuid),
         :ok <-
           if(Scope.opened_watch?(conn, watch),
             do: :ok,
             else: check_peer_domain(conn, watch.domain)
           ),
         true <- Scope.watch?(conn, watch) do
      {:ok, watch}
    else
      %Plug.Conn{} = halted -> halted
      _ -> reply(conn, 410, %{error: "That pull request watch is already gone."})
    end
  end

  defp check_peer_domain(conn, domain) do
    if domain in (conn.assigns[:peer_domains] || []) do
      :ok
    else
      reply(conn, 403, %{error: "This pull request watch is outside your allowed domains."})
    end
  end

  defp watching(watch),
    do: %{
      "status" => "watching",
      "watch_id" => watch.id,
      "repo_slug" => watch.repo_slug,
      "pr_number" => watch.pr_number
    }

  defp parse_pr_target("agent", ref) when is_binary(ref) and ref != "", do: {:ok, {:agent, ref}}
  defp parse_pr_target("thread", ref) when is_binary(ref) and ref != "", do: {:ok, {:thread, ref}}
  defp parse_pr_target("worker", ref) when is_binary(ref) and ref != "", do: {:ok, {:worker, ref}}
  defp parse_pr_target(_, _), do: {:error, "Choose who should wake for this pull request."}

  defp parse_positive_int(n) when is_integer(n) and n > 0, do: n

  defp parse_positive_int(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_positive_int(_), do: nil

  ## Updates

  def update(conn, %{"ask" => "update"} = params) do
    from = conn.assigns.peer_name

    with %{} = seen <- Wish.read(params),
         :ok <- Everywhere.take(from, seen, operator(conn).actor) do
      Logger.info("peer #{from} asked for the update to #{seen.version}")
      json(conn, ReadController.updates_json(conn.assigns.peer_domains))
    else
      nil -> reply(conn, 422, %{error: "Name the build and its release files."})
      {:error, reason} -> reply(conn, 409, %{error: UpdateComponents.problem(reason)})
    end
  end

  def update(conn, params) do
    with action when action != nil <- Updater.action(params),
         {:ok, status} <- Machine.run(action) do
      Logger.info("peer #{conn.assigns.peer_name} asked the updater for #{params["ask"]}")
      json(conn, status)
    else
      nil -> reply(conn, 422, %{error: "Name an action this machine's updater knows."})
      {:error, reason} -> reply(conn, 409, %{error: UpdateComponents.problem(reason)})
    end
  end

  ## Threads

  def project_offer(conn, params) do
    case Setup.offer(params, conn.assigns.peer_domains) do
      {:there, project} -> json(conn, %{state: :there, project: project_json(conn, project)})
      :can -> json(conn, %{state: :can})
      :clone -> json(conn, %{state: :clone})
      {:cannot, why} -> json(conn, %{state: :cannot, why: why})
    end
  end

  def project_set_up(conn, params) do
    %{peer_domains: domains, peer_name: from} = conn.assigns

    case Setup.run(params, domains, operator(conn).actor, from) do
      {:ok, project, note} -> json(conn, %{project: project_json(conn, project), note: note})
      :cloning -> json(conn, %{state: :cloning})
      {:refused, why} -> reply(conn, 422, %{error: why})
    end
  end

  def project_clone_stop(conn, %{"id" => id}) do
    Ontic.Projects.Clones.stop(id)
    json(conn, %{ok: true})
  end

  def project_lead(conn, params) do
    with {:ok, project} <- Setup.here(params, conn.assigns.peer_domains),
         {:ok, project} <- lead_pinned(conn, project, params) do
      json(conn, %{pin: LeadPin.wire(project, conn.assigns.peer_domains)})
    else
      {_cannot_or_error, why} -> reply(conn, 422, %{error: why})
    end
  end

  defp lead_pinned(conn, project, %{"take" => true} = params),
    do: LeadPin.take(project, operator(conn).actor, params["pin"])

  defp lead_pinned(conn, project, %{"pin" => %{} = pin}),
    do: LeadPin.learn(project, pin, conn.assigns.peer_name, operator(conn).actor)

  defp lead_pinned(_conn, _project, _params),
    do: {:error, "Send the pin, or ask to run the PM."}

  defp project_json(conn, project) do
    lead = Lead.chat_for(project, conn.assigns.peer_domains)

    %{
      slug: project.slug,
      name: project.name,
      lead: lead && Map.take(lead, [:slug, :name])
    }
  end

  def thread_choices(conn, params) do
    domains = thread_domains(conn, params)

    projects =
      for p <- Ontic.Projects.list(as: :owner),
          p.domain in domains,
          p.lead_agent_id != nil or params["leadless"] == "1",
          do: %{project: p.slug, name: p.name, domain: p.domain}

    domain = Ontic.Threads.standalone_domain()

    choices =
      if domain in conn.assigns.peer_domains do
        [%{project: nil, name: "Standalone", domain: domain} | projects]
      else
        projects
      end

    json(conn, %{choices: choices ++ opened_choices(conn, params)})
  end

  # The projects that the owner opened to the link with all of them. An older Ontic does not ask.
  defp opened_choices(conn, %{"shared" => "1"}) do
    with {:opened, only} <- Scope.wide_reach(conn) do
      shared = Shared.with_link(only)

      for {_id, p} <- Enum.sort_by(shared.projects, fn {_id, p} -> p.name end),
          p.lead_agent_id != nil and p.lead_agent_id not in shared.strange,
          do: %{project: p.slug, name: p.name, domain: p.domain}
    else
      _own_alone -> []
    end
  end

  defp opened_choices(_conn, _older), do: []

  def thread_create(conn, params) do
    domains = thread_domains(conn, params)

    opened = Scope.opened_project(conn, params["project"])

    result =
      Repo.transact(fn ->
        with true <- domains != [] or opened != nil,
             {:ok, bind} <- starter(params, domains),
             opts = [by: :owner, account: text(params["account"]), bind: bind],
             {:ok, thread} <- start_thread(conn, opened, params["project"], domains, opts),
             :ok <- link_login(conn, thread) do
          {:ok, thread}
        else
          {:error, _} = error -> error
          _ -> {:error, :domain}
        end
      end)

    case result do
      {:ok, thread} ->
        OnticWeb.Live.Shell.moved(thread)

        json(conn, %{slug: thread.id, path: Remote.thread_path(Ontic.Instances.name(), thread.id)})

      {:error, :domain} ->
        reply(conn, 403, %{
          error: "This thread is outside the allowed domains. Check the machine and focus."
        })

      {:error, {:refused, words}} ->
        reply(conn, 422, %{error: words})

      {:error, _} ->
        reply(conn, 422, %{error: "Check the chat agent and its profile on this machine."})
    end
  end

  defp start_thread(_conn, nil, slug, domains, opts) do
    with {:ok, thread} <- create_thread(slug, domains, opts),
         do:
           if(Ontic.Threads.domain(thread) in domains, do: {:ok, thread}, else: {:error, :domain})
  end

  # Its PM can lead a closed project too, and then the link would not see the thread.
  defp start_thread(conn, opened, _slug, _domains, opts) do
    only = Scope.one(conn)

    with {:ok, thread} <- Ontic.Threads.create(opened, %{}, [link: only] ++ opts) do
      if only |> Shared.with_link() |> Shared.open?(:thread, thread.id),
        do: {:ok, thread},
        else: {:error, :domain}
    end
  end

  defp thread_domains(conn, params) do
    case Map.get(params, "domains", "work,personal") do
      value when is_binary(value) ->
        requested = String.split(value, ",")
        Enum.filter(conn.assigns.peer_domains, &(to_string(&1) in requested))

      _ ->
        []
    end
  end

  # The owner's own New page on another machine calls this route too, and names no starter.
  # Such a thread is theirs, whatever else the call says. A parent counts only for a thread
  # an agent starts, and only one this machine may see.
  defp starter(params, domains) do
    case params["starter"] do
      nil ->
        {:ok, %{}}

      name when is_binary(name) ->
        if String.trim(name) == "",
          do: {:ok, %{}},
          else: {:ok, Ontic.Threads.Starter.agent(name, parent(params, domains))}

      _other ->
        {:error, :invalid}
    end
  end

  defp parent(%{"parent_thread_id" => id}, domains) when is_binary(id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         %Ontic.Threads.Thread{} = thread <- Ontic.Threads.get(id),
         true <- Ontic.Threads.domain(thread) in domains do
      "thread:" <> id
    else
      _none -> nil
    end
  end

  defp parent(_params, _domains), do: nil

  defp create_thread(nil, _domains, opts), do: Ontic.Threads.create_standalone(%{}, opts)

  defp create_thread(slug, domains, opts) when is_binary(slug) do
    case Ontic.Projects.get_by_slug(slug, as: :owner) do
      %Project{} = project ->
        if project.domain in domains,
          do: Ontic.Threads.create(project, %{}, opts),
          else: {:error, :domain}

      nil ->
        {:error, :domain}
    end
  end

  defp create_thread(_, _, _), do: {:error, :invalid}

  def thread(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      {page, _state, _id} =
        RemoteThread.page(thread,
          limit: limit(params["limit"]),
          before: params["before"],
          after: params["after"],
          turn: turn(params["turn"]),
          agents: params["agents"] == "1",
          at: turn_at(params),
          only: Scope.one(conn),
          opened: opened?(conn),
          reach: reads_by(conn)
        )

      {entries, _known} = known_entries(conn, page, thread)
      json(conn, told(conn, "page", %{page | "entries" => entries}))
    end
  end

  def thread_stream(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      :ok = Manager.subscribe()
      Phoenix.PubSub.subscribe(Ontic.PubSub, Thread.topic(thread))
      Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
      if steps?(conn), do: Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Previews.topic())

      if thread.record,
        do: Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Threads.topic(thread.record.id))

      # Its terminals, what waits beside them and how a command of the owner's ended there.
      if Thread.conversation(thread) && not opened?(conn) do
        Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())
        send(self(), :thread_terminals)
      end

      # A settle and a new ask, for the cards in their places.
      if steps?(conn), do: Phoenix.PubSub.subscribe(Ontic.PubSub, Attention.topic())
      holds = if steps?(conn), do: RemoteHolds.open(thread), else: %{}

      side = if steps?(conn), do: side_chat(conn, thread)
      since = DateTime.utc_now()
      before = Runtime.lookup(thread.key)
      if before, do: Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(before))

      # The ring and the live events meet at the page's sequence number.
      {page, state, id} =
        RemoteThread.page(thread,
          limit: limit(params["limit"]),
          only: Scope.one(conn),
          opened: opened?(conn),
          reach: reads_by(conn)
        )

      {entries, facts} = known_entries(conn, page, thread)
      page = Map.merge(page, %{"entries" => entries, "side" => side})
      page = Map.merge(page, how_it_does(conn, thread, id))
      if id && id != before, do: Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))

      conn =
        conn
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_content_type("text/event-stream")
        |> send_chunked(200)

      # A page that says itself when the owner saw the thread gets the time to say it with. An
      # older one, and one that may not mark it read, does not: there an open stream counts.
      visits = if params["visits"] == "page" and not opened?(conn), do: :page, else: :stream
      if visits == :stream, do: visited(thread)

      case event(conn, "page", put_at(page, visits)) do
        {:ok, conn} ->
          beat = Process.send_after(self(), :thread_heartbeat, ReadController.heartbeat_ms())
          Process.send_after(self(), :thread_usage, @usage_ms)
          Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.HostCatalog.topic())
          status = page["status"] && String.to_existing_atom(page["status"])

          queued =
            for %{"queued" => true, "message_id" => mid} = entry <- page["entries"],
                into: %{},
                do: {mid, entry}

          stream = %{
            thread: thread,
            visits: visits,
            id: id,
            since: since,
            seen: MapSet.new([page["session_id"]]),
            state: state,
            status: status,
            live: page["live"],
            waits: (page["live"] || %{})["waits"] || [],
            plan: page["plan"],
            thought: page["thought"],
            thought_wait: nil,
            # The entry of the turn that ended last, until its receipt is known.
            run: nil,
            beat: beat,
            queued: queued,
            facts: facts,
            ended: page["ended"],
            place: page["thread"]["place"],
            asked: page["late"] && ask_later(thread, id, 0),
            usage: read_usage(conn, thread),
            # Whether the page last heard of its terminals, nil before, and the read that is on its way.
            terminals?: nil,
            terminals_read: nil,
            starts: [],
            quiet_stop: false,
            turn_over: nil,
            limit: limit(params["limit"]),
            reroutes: reroutes(conn, id),
            moves: RemoteMove.open(page["entries"]),
            councils: RemoteCouncil.open(page["entries"]),
            holds: holds,
            counts: nil,
            health: page["health"],
            # How full the context is, as the session last said, before its row has it.
            fill: nil,
            commands: page["commands"],
            unread: Map.new(RemoteActivity.unread(page["entries"]), &{&1["id"], &1}),
            # The cards of swarms this stream sent, by swarm, and whether they are read again soon.
            swarms: %{},
            swarms_wait: nil
          }

          stream = if steps?(conn), do: put_swarms(stream, page["entries"]), else: stream

          # The page does not wait for them.
          send(self(), :thread_counts)

          # A write that fails says that the reading machine hung up. The plug still owes a conn.
          case follow(conn, stream) do
            %Plug.Conn{} = conn -> conn
            {:error, _closed} -> conn
          end

        {:error, _closed} ->
          conn
      end
    end
  end

  # The login's numbers, read beside the stream since the command takes seconds.
  defp read_usage(conn, thread) do
    domains = conn.assigns[:peer_domains] || []

    if steps?(conn) do
      Task.Supervisor.async_nolink(Ontic.Usage.Tasks, fn ->
        RemoteUsage.json(thread, domains)
      end).ref
    end
  end

  # Beside the stream, since a terminal that is busy can take its time to answer. A link that may not
  # have them hears that nothing is known.
  defp read_terminals(conn, thread) do
    name = conn.assigns.peer_name
    key = Thread.conversation(thread)

    Task.Supervisor.async_nolink(Ontic.Usage.Tasks, fn ->
      if Terminals.for_link?(name),
        do: Terminals.Linked.news(key),
        else: %{open: nil, waits: []}
    end).ref
  end

  # A session that did not answer in time is asked again, beside the stream and with longer and
  # longer pauses. Once it answers the stream ends, and the reading machine comes back for a
  # fresh page, an older one too.
  defp ask_later(thread, id, tries) do
    if tries == 0,
      do:
        Logger.warning(
          "thread #{thread.slug}: session #{id} gave no answer to a linked page, so its stream asks again"
        )

    ref = make_ref()
    Process.send_after(self(), {:ask_again, ref}, Runtime.ask_pause(tries))
    {ref, tries}
  end

  # One live thread's events, until the reading machine hangs up.
  defp follow(conn, %{id: id, usage: usage, asked: asked, terminals_read: terminals} = s) do
    receive do
      # It speaks again, so all it has is there for the next page.
      {:session, ^id, _payload} when is_tuple(asked) ->
        conn

      {:ask_again, ref} when is_tuple(asked) and ref == elem(asked, 0) ->
        task = Task.Supervisor.async_nolink(Ontic.Usage.Tasks, fn -> Runtime.info(id) end)
        follow(conn, %{s | asked: {task.ref, elem(asked, 1)}})

      # No answer from one that is gone brings a fresh page too, which says so.
      {ref, answer} when is_tuple(asked) and ref == elem(asked, 0) ->
        Process.demonitor(ref, [:flush])

        if Runtime.late?(answer, id),
          do: follow(conn, %{s | asked: ask_later(s.thread, id, elem(asked, 1) + 1)}),
          else: conn

      {:DOWN, ref, :process, _pid, _reason} when is_tuple(asked) and ref == elem(asked, 0) ->
        conn

      # The web server stops, as in `ReadController`'s event stream.
      {:EXIT, _server, :shutdown} = stop ->
        send(self(), stop)
        conn

      {^usage, json} when is_reference(usage) ->
        Process.demonitor(usage, [:flush])
        s = %{s | usage: nil}
        if json, do: emit(conn, s, "usage", json), else: follow(conn, s)

      {:DOWN, ^usage, :process, _pid, _reason} when is_reference(usage) ->
        follow(conn, %{s | usage: nil})

      {^terminals, now} when is_reference(terminals) ->
        Process.demonitor(terminals, [:flush])
        emit(conn, %{s | terminals?: now.open != nil, terminals_read: nil}, "terminals", now)

      {:DOWN, ^terminals, :process, _pid, _reason} when is_reference(terminals) ->
        follow(conn, %{s | terminals_read: nil})

      # A scan may have found another account signed in.
      {:host_catalog, :updated} ->
        follow(conn, %{s | usage: usage || read_usage(conn, s.thread)})

      :thread_usage ->
        Process.send_after(self(), :thread_usage, @usage_ms)
        follow(conn, %{s | usage: usage || read_usage(conn, s.thread)})

      {:session, ^id, {:event, stamped}} when is_binary(id) ->
        {state, changed} = RemoteThread.step(s.state, stamped, id, Scope.one(conn))
        started = RemoteLines.start(state, stamped, id)
        {lines, starts} = started |> List.wrap() |> RemoteLines.settle(reads_by(conn))
        over = Thread.turn_over(stamped, s.turn_over)
        s = %{s | state: state, starts: starts ++ s.starts, turn_over: over}
        s = if asked_helper?(state, stamped), do: put_waits(conn, s), else: s
        asked = RemoteMove.start(state, stamped, id)
        council = RemoteCouncil.start(state, stamped, id)

        with {:ok, conn} <- maybe_dropped(conn, Entries.dropped(stamped)),
             {:ok, conn, s} <- maybe_entries(conn, s, changed ++ lines),
             # A new ask replaces the one before it, whose card says so.
             {:ok, conn, s} <- if(asked, do: maybe_moves(conn, s, [asked]), else: {:ok, conn, s}),
             {:ok, conn, s} <-
               if(council, do: put_council(conn, s, council), else: {:ok, conn, s}),
             {:ok, conn, s} <- maybe_live(conn, s),
             {:ok, conn, s} <- maybe_plan(conn, s),
             {:ok, conn, s} <- maybe_thought(conn, s),
             do: follow(conn, s)

      # An agent read a message this thread sent it.
      {:session, ^id, :message_read} when is_binary(id) ->
        case RemoteActivity.read_since(Map.values(s.unread)) do
          [] -> follow(conn, s)
          runs -> emit_again(conn, s, runs)
        end

      # What the turn cited is counted once it is over.
      {:session, ^id, {:turn_report, %{seq: seq}}} when is_binary(id) ->
        follow_receipt(conn, s, seq)

      :thread_thought ->
        with {:ok, conn, s} <- maybe_thought(conn, %{s | thought_wait: nil}), do: follow(conn, s)

      {:session, ^id, {:status, status}} when is_binary(id) ->
        {state, changed} =
          case status do
            :running ->
              {Entries.open_turn(s.state), []}

            ended when ended in [:idle, :ended] ->
              RemoteThread.finish(s.state, id, Scope.one(conn))

            _other ->
              {s.state, []}
          end

        # A worker the turn started can have failed since.
        {lines, starts} =
          if status in [:idle, :ended],
            do: RemoteLines.settle(s.starts, reads_by(conn)),
            else: {[], s.starts}

        changed = changed ++ lines ++ end_line(s, status)
        s = %{s | state: state, status: status, starts: starts, quiet_stop: false}
        if status in [:idle, :ended] and s.visits == :stream, do: visited(s.thread)
        send(self(), :thread_counts)

        with {:ok, conn, s} <- maybe_entries(conn, s, changed),
             {:ok, conn, s} <- say_status(conn, s),
             {:ok, conn, s} <- maybe_plan(conn, s),
             {:ok, conn, s} <- maybe_thought(conn, s),
             {:ok, conn, s} <- maybe_rerouted(conn, s) do
          if status == :ended, do: emit_ended(conn, s), else: follow(conn, s)
        end

      # A helper answered or ended, or a council got a seat or lost one.
      {:session, ^id, {:helper, info}} when is_binary(id) ->
        send(self(), :thread_counts)

        with {:ok, conn, s} <- maybe_live(conn, put_waits(conn, s, info.helper_id)),
             do: follow(conn, s)

      {:session, ^id, {:helper_stopped, helper}} when is_binary(id) ->
        send(self(), :thread_counts)
        with {:ok, conn, s} <- maybe_live(conn, put_waits(conn, s, helper)), do: follow(conn, s)

      {:thread, _topic, {:council, id}} ->
        with {:ok, conn, s} <- council_moved(conn, s, id),
             {:ok, conn, s} <- maybe_live(conn, put_waits(conn, s)),
             do: follow(conn, s)

      # Its row has this at the turn's end.
      {:session, ^id, {:fill, fill}} when is_binary(id) ->
        with {:ok, conn, s} <- maybe_health(conn, %{s | fill: {id, fill}}), do: follow(conn, s)

      # Its servers were asked again, or the program offers other commands.
      {:session, ^id, {what, _new}} when is_binary(id) and what in [:mcp_status, :commands] ->
        with {:ok, conn, s} <- maybe_health(conn, s), do: follow(conn, s)

      {:session, ^id, {:mode, mode}} when is_binary(id) ->
        emit(conn, s, "status", status_json(conn, s, mode))

      {:session, ^id, {:owner_delivered, mid}} when is_binary(id) ->
        case Map.pop(s.queued, mid) do
          {nil, _} ->
            follow(conn, s)

          {entry, queued} ->
            read = Map.merge(entry, %{"queued" => false, "read_at" => DateTime.utc_now()})
            emit_entries(conn, %{s | queued: queued}, [read])
        end

      {:session, ^id, {:notices_together, mid, n}} when is_binary(id) ->
        line = Entries.notices_line(mid, n, DateTime.utc_now())
        emit_entries(conn, s, RemoteThread.entry_json(line))

      {:session, ^id, {:inbox_delivered, row}} when is_binary(id) ->
        sender = Inbox.remote_sender(row) || Inbox.command_sender(row.message_id)

        case Entries.sent_prompt(row.message_id, row.text, DateTime.utc_now(), sender) do
          nil -> follow(conn, s)
          entry -> emit_entries(conn, s, RemoteThread.json(entry, id))
        end

      {:thread, _topic, {:said, entry}} ->
        [json] = RemoteThread.entry_json(entry)
        kept = json["kept"] && RemoteThread.told(json["kept"], s.thread, Scope.one(conn))
        json = %{json | "kept" => kept}

        # It is said before it is stored, and an opened thread shows a file once it is. So one
        # with files goes out again when the session took it.
        later? = opened?(conn) and json["attachments"] != []

        queued =
          if entry.queued or later?,
            do: Map.put(s.queued, entry.message_id, json),
            else: Map.delete(s.queued, entry.message_id)

        emit_entries(conn, %{s | queued: queued}, [
          if(later?, do: Map.put(json, "fresh", true), else: json)
        ])

      {:thread, topic, {:sent, entry}} ->
        if s.queued[entry.message_id]["kept"], do: send(self(), {:thread, topic, {:said, entry}})
        follow(conn, s)

      {:thread, _topic, {:unsaid, mid}} ->
        emit(conn, %{s | queued: Map.delete(s.queued, mid)}, "unsaid", %{"message_id" => mid})

      # Stop and send: the message that follows says why the turn stopped.
      {:thread, _topic, :send_now} ->
        follow(conn, %{s | quiet_stop: true})

      # A session started on this thread: its events follow from its start.
      {:thread, _topic, {:session, new}} when new != id ->
        follow_session(conn, s, new)

      # One that starts by itself, for the messages behind a switched turn.
      {:thread_changed, key} when key == s.thread.key ->
        case Runtime.lookup(key) do
          new when is_binary(new) and new != id -> follow_session(conn, s, new)
          _same -> follow_record(conn, s)
        end

      {:thread, _topic, :switched} ->
        with {:ok, conn, s} <- maybe_moves(conn, s) do
          case Thread.load(s.thread.slug) do
            %Thread{} = thread ->
              s = %{s | usage: read_usage(conn, thread)}
              emit_thread(conn, s, thread, RemoteThread.session(thread, id))

            nil ->
              follow(conn, s)
          end
        end

      # An ask to move the thread was answered, or the worktree of its move is made.
      {:thread_tucked, _id} ->
        with {:ok, conn, s} <- maybe_moves(conn, s), do: follow_record(conn, s)

      {:ledger_changed, %{tables: tables}} ->
        with {:ok, conn, s} <-
               if("holds" in tables, do: maybe_holds(conn, s), else: {:ok, conn, s}),
             do: follow(conn, s)

      # The owner allowed one of their MCP servers in this thread, or took that back.
      # A helper's turn ended and the owner's pick for its next one counts now.
      {:session, ^id, change} when is_binary(id) and change in [:own_servers, :switched] ->
        send(self(), {:thread, nil, :switched})
        follow(conn, s)

      # Someone asked beside this thread, so this stream watches the answer too.
      {:thread, _topic, :side_chat} ->
        if side = steps?(conn) && side_chat(conn, s.thread),
          do: emit(conn, s, "side", side),
          else: follow(conn, s)

      {:side_chat, _id, view} ->
        if steps?(conn),
          do: emit(conn, s, "side", side_json(conn, s.thread, newest_view(view))),
          else: follow(conn, s)

      # A post, a member or the state of a member's worker changed.
      {:swarm_changed, id} when is_map_key(s.swarms, id) ->
        follow(conn, swarms_later(s))

      {:thread_changed, {:worker, ref}} when s.swarms != %{} ->
        follow(conn, if(RemoteSwarm.member?(s.swarms, ref), do: swarms_later(s), else: s))

      :thread_swarms ->
        with {:ok, conn, s} <- maybe_swarms(conn, %{s | swarms_wait: nil}), do: follow(conn, s)

      # The owner opened or closed a project to such links, or gave one another lead.
      {:thread_changed, :lead} ->
        if sees?(conn, s), do: follow(conn, s), else: conn

      # The owner changed a link. One that lost something reads on only with a new request.
      :links_changed ->
        if sees?(conn, s), do: follow(conn, s), else: conn

      # The preview of its branch started or stopped, and the counts say how it stands.
      {:preview, path} ->
        if DiffDrawer.worktree(s.thread) == path, do: send(self(), :thread_counts)
        follow(conn, s)

      {:terminals_changed, key} ->
        if key == Thread.conversation(s.thread), do: send(self(), :thread_terminals)
        follow(conn, s)

      {:terminals_switched, _on?} ->
        send(self(), :thread_terminals)
        follow(conn, s)

      :thread_terminals ->
        follow(conn, %{s | terminals_read: read_terminals(conn, s.thread)})

      {:terminal_ran, key, ran} ->
        if key == Thread.conversation(s.thread) and Terminals.for_link?(conn.assigns.peer_name),
          do: emit(conn, s, "terminal_ran", ran),
          else: follow(conn, s)

      # The numbers of its header and how its session does, asked again with each heartbeat, turn
      # end and helper.
      :thread_counts ->
        with {:ok, conn, s} <- maybe_counts(conn, s),
             {:ok, conn, s} <- maybe_health(conn, s),
             do: follow(conn, s)

      :thread_heartbeat ->
        send(self(), :thread_counts)
        beat = Process.send_after(self(), :thread_heartbeat, ReadController.heartbeat_ms())
        # Members on other machines are as those last said, which tells this stream nothing.
        s = if s.swarms == %{}, do: s, else: swarms_later(s)

        # The owner let this link have terminals, or took that back.
        if s.terminals? != nil and s.terminals? != Terminals.for_link?(conn.assigns.peer_name),
          do: send(self(), :thread_terminals)

        with true <- sees?(conn, s),
             {:ok, conn} <- chunk(conn, ": heartbeat\n\n") do
          follow(conn, %{s | beat: beat})
        else
          _over -> conn
        end

      _other ->
        follow(conn, s)
    end
  end

  # Whether the link still stands as it was when the stream began, and may see the thread. A link
  # with both domains sees every one.
  defp sees?(conn, s) do
    PeerAuth.stands?(PeerAuth.link(conn)) and
      (Scope.one(conn) == nil or Scope.still?(conn, Thread.load(s.thread.slug)))
  end

  defp put_waits(conn, s, ended \\ nil),
    do: %{s | waits: RemoteActivity.waits(s.id, reads_by(conn), ended)}

  # A link that gets no steps reads an opened thread as one that is not its own.
  defp reads_by(conn), do: if(steps?(conn), do: Scope.reach(conn), else: Scope.one(conn))

  # Whether the event ends a call that asked a helper or a council, which runs from then on.
  defp asked_helper?(state, %{event: {:tool_updated, %{call_id: id, result: %{status: status}}}})
       when status == :completed do
    with run when is_binary(run) <- state.calls[id],
         %{calls: calls} <- state.runs[run] do
      Enum.any?(calls, &(&1.call_id == id and &1[:tool] in ["helpers.ask", "helpers.council"]))
    else
      _none -> false
    end
  end

  defp asked_helper?(_state, _stamped), do: false

  # The owner reads the thread on another machine's page. Only this one keeps their visits,
  # so without this it would stay unread (ontic.web.threads.req.remote_thread).
  defp visited(%Thread{kind: :chat, agent: %{} = agent} = thread),
    do: Ontic.Sessions.visit(agent, DateTime.utc_now(), Thread.thread_id(thread))

  defp visited(_worker), do: 0

  defp side_chat(conn, thread) do
    with %{id: id} <- SideChatLive.beside(thread),
         %{} = view <- Ontic.Runtime.SideChat.watch(id, self()) do
      side_json(conn, thread, view)
    else
      _none -> nil
    end
  end

  defp side_json(conn, thread, view), do: SideChatLive.json(view, thread, Scope.one(conn))

  # Each word of an answer sends the whole view, so only the newest one goes out.
  defp newest_view(view) do
    receive do
      {:side_chat, _id, newer} -> newest_view(newer)
    after
      0 -> view
    end
  end

  # A settle, a snooze that ends or a name saved elsewhere. This also comes with each
  # change of the session's state, so it reads the record alone and says only what is new.
  defp follow_record(conn, %{thread: %{record: %{id: id} = was} = thread} = s) do
    case Ontic.Threads.get(id) do
      %{} = record ->
        if Act.json(record) == Act.json(was) do
          follow(conn, s)
        else
          thread =
            if record.project_id == was.project_id,
              do: %{thread | record: record},
              else: Thread.load(thread.slug)

          emit_thread(conn, s, thread, RemoteThread.session(thread, s.id))
        end

      nil ->
        follow(conn, s)
    end
  end

  # An agent's own chat, settled or snoozed on its agent.
  defp follow_record(conn, %{thread: %{kind: :chat, agent: %{id: id} = was} = thread} = s) do
    with %{} = agent <- Ontic.Agents.get(id),
         true <- Act.chat_json(agent) != Act.chat_json(was) do
      thread = %{thread | agent: agent}
      emit_thread(conn, s, thread, RemoteThread.session(thread, s.id))
    else
      _same -> follow(conn, s)
    end
  end

  defp follow_record(conn, s), do: follow(conn, s)

  # What the session did before the stream joined it comes from its ring, and
  # a message it took already no longer reads queued.
  defp follow_session(conn, s, new) do
    if opened?(conn) and not Scope.still?(conn, Thread.load(s.thread.slug)),
      do: conn,
      else: join_session(conn, s, new)
  end

  defp join_session(conn, s, new) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(new))
    {state, changed, status, late?} = RemoteThread.join(new, Scope.one(conn))
    waiting = MapSet.new(Inbox.waiting(new), & &1.message_id)

    {queued, sent} =
      Map.split_with(s.queued, fn {mid, entry} -> entry["kept"] || mid in waiting end)

    # Where the thread went on otherwise comes before the messages that waited for it. A session
    # that only wakes, as after a restart, has its divider further up already.
    switch = if new in s.seen, do: [], else: RemoteThread.took_over(new, Scope.one(conn), s.since)
    seen = MapSet.put(s.seen, new)

    asked = if late?, do: ask_later(s.thread, new, 0)
    s = %{s | id: new, seen: seen, state: state, status: status, queued: queued, asked: asked}
    s = put_waits(conn, s)
    s = %{s | reroutes: reroutes(conn, new)}
    sent = for {_mid, entry} <- sent, do: %{entry | "queued" => false}

    with {:ok, conn, s} <- maybe_entries(conn, s, switch ++ sent ++ changed),
         {:ok, conn, s} <- say_status(conn, s),
         # The new session's own list, also when it looks like the one before it.
         {:ok, conn, s} <- maybe_plan(conn, %{s | plan: nil}),
         {:ok, conn, s} <- maybe_thought(conn, %{s | thought: :unsaid}),
         {:ok, conn, s} <- arrived(conn, s),
         {:ok, conn, s} <- maybe_health(conn, s),
         do: settle_ended(conn, s, Thread.session(new))
  end

  # The first session after a move runs in the new folder, which the header shows.
  defp arrived(conn, %{place: nil} = s), do: {:ok, conn, s}

  defp arrived(conn, s) do
    json =
      RemoteThread.thread_json(s.thread, RemoteThread.session(s.thread, s.id), Scope.one(conn))

    with {:ok, conn} <- event(conn, "thread", json),
         do: {:ok, conn, %{s | place: json["place"]}}
  end

  # A turn that ended early leaves the object its own page draws, with Retry.
  defp emit_ended(conn, s) do
    case RemoteThread.ended_json(s.thread, Scope.one(conn)) do
      nil -> emit_moved(conn, s)
      ended -> emit(conn, %{s | ended: ended}, "ended", ended)
    end
  end

  # A move that waited for the turn is done with it (ontic.web.threads.req.place_button).
  defp emit_moved(conn, s) do
    with %Thread{} = thread <- Thread.load(s.thread.slug),
         %Session{} = session <- Thread.session(s.id),
         session = %{session | status: :ended},
         true <- RemoteThread.thread_json(thread, session, Scope.one(conn))["place"] != s.place do
      emit_thread(conn, s, thread, session)
    else
      _same -> follow(conn, s)
    end
  end

  # The owner may move the thread to a project of another domain while a machine follows it.
  # Its stream ends there, and a new one is refused.
  defp emit_thread(conn, s, thread, session) do
    if Scope.still?(conn, thread) do
      json = RemoteThread.thread_json(thread, session, Scope.one(conn))
      emit(conn, %{s | thread: thread, place: json["place"]}, "thread", json)
    else
      conn
    end
  end

  defp settle_ended(conn, %{ended: %{} = ended} = s, %Session{} = session),
    do:
      emit(
        conn,
        %{s | ended: nil},
        "ended",
        TurnEnd.settled_json(ended, session, Scope.one(conn))
      )

  defp settle_ended(conn, s, _session), do: follow(conn, s)

  defp emit(conn, s, event, data) do
    case event(conn, event, data) do
      {:ok, conn} -> follow(conn, s)
      {:error, _closed} -> conn
    end
  end

  defp emit_entries(conn, s, []), do: follow(conn, s)

  defp emit_entries(conn, s, changed) do
    with {:ok, conn, s} <- maybe_entries(conn, s, changed), do: follow(conn, s)
  end

  defp maybe_entries(conn, s, []), do: {:ok, conn, s}

  defp maybe_entries(conn, s, changed) do
    s = %{s | run: Enum.find(changed, s.run, &is_map_key(&1, "turn"))}
    {changed, facts} = RemoteThread.with_facts(changed, key_focus(conn), s.facts)
    s = put_unread(s, changed)
    s = if steps?(conn), do: put_swarms(s, changed), else: s

    live = RemoteThread.live(s.state, s.waits, Scope.one(conn))

    case event(conn, "entries", %{"entries" => changed, "live" => live}) do
      {:ok, conn} -> {:ok, conn, %{s | facts: facts, live: live}}
      {:error, _closed} -> conn
    end
  end

  defp maybe_counts(conn, s) do
    counts =
      if steps?(conn),
        do: RemoteTabs.counts(s.thread, RemoteTabs.seen_by(conn)),
        else: s.counts

    with true <- counts != s.counts,
         {:ok, conn} <- event(conn, "counts", counts) do
      {:ok, conn, %{s | counts: counts}}
    else
      false -> {:ok, conn, s}
      {:error, _closed} -> conn
    end
  end

  # What an opened thread does not say (`RemoteThread.opened_json/3`).
  defp how_it_does(conn, thread, id, said \\ nil) do
    session = if steps?(conn), do: thread |> RemoteThread.session(id) |> just_said(said)
    health = if steps?(conn), do: RemoteHealth.json(thread, session, Scope.reach(conn))

    commands = if not opened?(conn), do: RemoteHealth.commands_json(thread, id)
    %{"health" => health, "commands" => commands}
  end

  defp just_said(%{id: id} = session, {id, fill}), do: %{session | fill: fill}
  defp just_said(session, _none), do: session

  defp maybe_health(conn, s) do
    now = how_it_does(conn, s.thread, s.id, s.fill)

    Enum.reduce_while(["health", "commands"], {:ok, conn, s}, fn name, {:ok, conn, s} ->
      key = String.to_existing_atom(name)

      if now[name] == Map.fetch!(s, key) do
        {:cont, {:ok, conn, s}}
      else
        case event(conn, name, %{name => now[name]}) do
          {:ok, conn} -> {:cont, {:ok, conn, Map.put(s, key, now[name])}}
          {:error, _closed} -> {:halt, conn}
        end
      end
    end)
  end

  # The cards that ask to move the thread, each when it changed, with those of the asks `new`.
  defp maybe_moves(conn, s, new \\ [])
  defp maybe_moves(conn, %{moves: moves} = s, []) when moves == %{}, do: {:ok, conn, s}

  defp maybe_moves(conn, %{moves: moves} = s, new) do
    cards =
      s.thread.slug
      |> Thread.load()
      |> RemoteMove.cards(Map.keys(moves) ++ new, Scope.one(conn))

    changed = Enum.reject(cards, &(&1 == moves[&1["item"]]))
    maybe_entries(conn, %{s | moves: RemoteMove.open(cards)}, changed)
  end

  # The card of a council the thread just asked, or of one whose member moved. One that all have
  # answered changes no more.
  defp council_moved(conn, %{councils: councils} = s, id) do
    case councils do
      %{^id => %{"id" => entry, "at" => at}} ->
        put_council(conn, s, %{id: entry, council_id: id, at: at})

      _not_here ->
        {:ok, conn, s}
    end
  end

  # What the owner answered, and what an agent asks now.
  defp maybe_holds(conn, s) do
    if steps?(conn) do
      {holds, changed} = RemoteHolds.changed(s.thread, s.holds, Scope.reach(conn))
      maybe_entries(conn, %{s | holds: holds}, changed)
    else
      {:ok, conn, s}
    end
  end

  defp put_council(conn, %{councils: councils} = s, %{council_id: id} = entry) do
    cards = RemoteCouncil.cards(s.thread, [entry], Scope.one(conn))
    changed = Enum.reject(cards, &(&1 == councils[id]))
    s = %{s | councils: councils |> Map.delete(id) |> Map.merge(RemoteCouncil.open(cards))}
    maybe_entries(conn, s, changed)
  end

  # The swarms whose cards went out change after that.
  defp put_swarms(%{swarms: known} = s, entries) do
    cards = RemoteSwarm.cards(entries)
    for {id, _entry} <- cards, not is_map_key(known, id), do: :ok = Swarms.subscribe(id)
    %{s | swarms: Map.merge(known, cards)}
  end

  # Members change state in bursts, so the cards are read once for all of them.
  defp swarms_later(%{swarms_wait: nil} = s),
    do: %{s | swarms_wait: Process.send_after(self(), :thread_swarms, @swarms_ms)}

  defp swarms_later(s), do: s

  # The cards that changed go out again, and those of deleted swarms go.
  defp maybe_swarms(conn, %{swarms: was} = s) do
    {gone, now} =
      was |> RemoteSwarm.again(reads_by(conn)) |> Enum.split_with(&(elem(&1, 1) == nil))

    s = %{s | swarms: Map.new(now)}

    with {:ok, conn} <- maybe_dropped(conn, for({id, nil} <- gone, do: was[id]["id"])),
         do: maybe_entries(conn, s, for({id, entry} <- now, entry != was[id], do: entry))
  end

  # The entries of a reply the program took back.
  defp maybe_dropped(conn, []), do: {:ok, conn}

  defp maybe_dropped(conn, ids) do
    with {:error, _closed} <- event(conn, "dropped", %{"ids" => ids}), do: conn
  end

  # What the agent does now, and the program's own work beside the turn or after it, change
  # with no entry too. A link that gets no steps hears of neither, only whether something works.
  defp maybe_live(conn, s) do
    live = RemoteThread.live(s.state, s.waits, Scope.one(conn))

    if told_live(conn, live) == told_live(conn, s.live),
      do: {:ok, conn, s},
      else: say_status(conn, s)
  end

  defp told_live(conn, live),
    do: if(steps?(conn), do: live, else: live && Map.take(live, ["works"]))

  # The line under a turn that stopped, or a session that a switch ended, as on the thread's
  # own page (ontic.web.threads.req.turn_end_lines).
  defp end_line(%{status: was, thread: thread} = s, :idle) when was in [:running, :waiting] do
    case Thread.ended_turn(s.id, s.turn_over) do
      %{stop_reason: "cancelled"} when s.quiet_stop -> []
      turn -> turn |> TurnEnd.line(Thread.harness(thread)) |> line_json()
    end
  end

  defp end_line(%{thread: thread} = s, :ended) do
    case Thread.session(s.id) do
      %Session{kind: :chat, end_reason: :harness_switched} = session ->
        session |> TurnEnd.switched(thread.record) |> line_json()

      _other ->
        []
    end
  end

  defp end_line(_s, _status), do: []

  defp line_json(nil), do: []
  defp line_json(line), do: RemoteThread.entry_json(line)

  defp say_status(conn, s) do
    json = status_json(conn, s, nil)

    case event(conn, "status", json) do
      {:ok, conn} -> {:ok, conn, %{s | live: json["live"]}}
      {:error, _closed} -> conn
    end
  end

  # A program says which model answered only as the turn ends. When it was another one than
  # before, the switch stands above rows sent already, and older ones name their model, so the
  # newest page goes out again (ontic.web.threads.req.turn_provenance).
  defp maybe_rerouted(conn, %{status: :idle, id: id} = s) do
    with count when count != s.reroutes <- reroutes(conn, id),
         {page, state, _id} =
           RemoteThread.page(s.thread, limit: s.limit, only: Scope.one(conn), opened: false),
         true <- answered?(page["entries"]) do
      # What the turn cited comes next, for the row as this page draws it.
      same_turn? = &(s.run != nil and &1["turn"] == s.run["turn"])
      run = Enum.find(page["entries"], s.run, same_turn?)
      {entries, facts} = known_entries(conn, page, s.thread)
      page = Map.merge(page, %{"entries" => entries, "side" => side_chat(conn, s.thread)})

      s = %{
        s
        | reroutes: count,
          state: state,
          facts: facts,
          live: page["live"],
          plan: page["plan"],
          thought: page["thought"],
          run: run,
          asked: page["late"] && ask_later(s.thread, id, 0)
      }

      with {:ok, conn} <- event(conn, "page", put_at(page, s.visits)),
           {:ok, conn} <-
             event(conn, "models", %{"from" => RemoteThread.models(s.thread, id, Scope.one(conn))}),
           do: {:ok, conn, s}
    else
      _same_or_not_stored_yet -> {:ok, conn, s}
    end
  end

  defp maybe_rerouted(conn, s), do: {:ok, conn, s}

  # Whether the page holds the answer below its last switch. A program can store it a moment
  # later, and a page without it would take it from the reader. The next turn's end tries again.
  defp answered?(entries) do
    entries
    |> Enum.reverse()
    |> Enum.take_while(&(&1["type"] != "switch"))
    |> then(
      &(length(&1) < length(entries) and Enum.any?(&1, fn row -> row["type"] == "agent" end))
    )
  end

  # An opened thread names no model.
  defp reroutes(conn, id) do
    if is_binary(id) and not opened?(conn),
      do: [id] |> Provenance.read() |> Provenance.reroutes() |> length(),
      else: 0
  end

  # The step list of the running turn, whole, each time it changes, and empty once the turn is
  # over (ontic.web.threads.req.linked_plan).
  defp maybe_plan(conn, %{state: %{plan: plan}} = s) do
    if not steps?(conn) or plan == s.plan do
      {:ok, conn, s}
    else
      case event(conn, "plan", %{"plan" => plan}) do
        {:ok, conn} -> {:ok, conn, %{s | plan: plan}}
        {:error, _closed} -> conn
      end
    end
  end

  defp key_focus(conn), do: ReadController.key_focus(conn.assigns[:peer_domains])

  defp known_entries(conn, page, thread),
    do:
      RemoteThread.with_facts(
        page["entries"],
        key_focus(conn),
        RemoteThread.known(thread, if(opened?(conn) and steps?(conn), do: Scope.reach(conn)))
      )

  # The last line of what the turn thinks, once a second at most, and nil once the turn is over.
  defp maybe_thought(conn, s) do
    thought = RemoteThread.thought(s.state)
    # What starts, stops or ends goes out at once.
    grows? =
      match?({%{"id" => id, "live" => live}, %{"id" => id, "live" => live}}, {thought, s.thought})

    if not steps?(conn) or thought == s.thought or (grows? and s.thought_wait != nil) do
      {:ok, conn, s}
    else
      wait = s.thought_wait || Process.send_after(self(), :thread_thought, @thought_ms)

      case event(conn, "thought", %{"thought" => thought}) do
        {:ok, conn} -> {:ok, conn, %{s | thought: thought, thought_wait: wait}}
        {:error, _closed} -> conn
      end
    end
  end

  # The line of the turn that just ended goes out again with what it cited.
  defp follow_receipt(conn, %{id: id, run: %{"turn" => [id, seq]} = run} = s, seq) do
    {runs, facts} = RemoteThread.with_facts([run], key_focus(conn), s.facts)
    s = %{s | run: nil, facts: facts}

    if match?([%{"receipt" => _}], runs) and steps?(conn),
      do: emit_again(conn, s, runs),
      else: follow(conn, s)
  end

  defp follow_receipt(conn, s, _seq), do: follow(conn, s)

  # Entries that the page has already, with something new in them.
  defp emit_again(conn, s, entries) do
    live = RemoteThread.live(s.state, s.waits, Scope.one(conn))
    emit(conn, put_unread(s, entries), "entries", %{"entries" => entries, "live" => live})
  end

  # The turns with a message that nobody read yet, until it is.
  defp put_unread(s, entries) do
    unread = Map.new(RemoteActivity.unread(entries), &{&1["id"], &1})
    %{s | unread: s.unread |> Map.drop(Enum.map(entries, & &1["id"])) |> Map.merge(unread)}
  end

  defp status_json(conn, s, mode),
    do:
      %{
        "status" => s.status && to_string(s.status),
        "session_id" => s.id,
        "late" => is_tuple(s.asked),
        "begins" => RemoteThread.begins?(s.id, s.status),
        "mode" => mode && to_string(mode),
        "live" => RemoteThread.live(s.state, s.waits, Scope.one(conn))
      }
      |> put_at(s.visits)

  defp put_at(json, :page), do: Map.put(json, "at", DateTime.to_iso8601(DateTime.utc_now()))
  defp put_at(json, :stream), do: json

  # Every event of a thread's stream goes out here.
  defp event(conn, event, data) do
    case told(conn, event, data) do
      # An opened thread leaves this one out.
      nil -> {:ok, conn}
      told -> chunk(conn, "event: #{event}\ndata: #{Jason.encode!(told)}\n\n")
    end
  end

  # A thread of a project the owner opened to a link with one domain (ontic.access.req.shared_project).
  defp opened?(conn), do: conn.assigns[:opened] == true

  # Whether the link gets what an agent does in a turn, step by step.
  defp steps?(conn), do: Scope.opens?(conn, :full)

  # What leaves this machine of a page or an event, on every link.
  defp told(conn, event, data) do
    case if(opened?(conn), do: opened_json(conn, event, data), else: data) do
      %{"entries" => entries} = told -> %{told | "entries" => RemoteDiff.without_paths(entries)}
      told -> told
    end
  end

  defp opened_json(conn, event, data) do
    files =
      for %{"entries" => entries} <- [data],
          %{"attachments" => files} <- entries,
          %{id: id} <- files,
          do: id

    only = Scope.one(conn)
    shares = conn.assigns[:peer_shares] || :messages
    data = if Scope.opens?(conn, :files), do: with_edits(conn, data, only), else: data
    ShownFiles.note(List.wrap(data["entries"]), only)
    RemoteThread.opened_json(event, data, Scope.owners_files(files, only), shares)
  end

  # The files a turn changed go out as those of the folder that the Diff shows there.
  defp with_edits(conn, %{"entries" => entries} = data, only) do
    if Enum.any?(entries, & &1["edited"]) do
      thread = Thread.load(conn.path_params["slug"])
      %{data | "entries" => RemoteDiff.within(entries, thread && RemoteDiff.root(thread, only))}
    else
      data
    end
  end

  defp with_edits(_conn, data, _only), do: data

  def thread_send(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- load_thread(conn, slug),
         :ok <- takes(conn, thread, params) do
      files = Attachments.taken(params["attachments"], file_scope(thread))
      # A message can be its files alone.
      said = text(params["text"]) || (files != [] && "")

      case {said, text(params["message_id"])} do
        {text, mid} when is_binary(text) and is_binary(mid) ->
          # A program that names itself is an agent, so its words are not the owner's.
          starter = text(params["starter"])
          files = files ++ picture(thread, params["picture"])

          own? = starter == nil and files == []
          # An opened thread starts no work for these words, and saves what they decide at full.
          owner? = own? and (not opened?(conn) or steps?(conn))

          case (own? && not opened?(conn) && instruct(conn, thread, mid, text)) || :conversation do
            :conversation ->
              deliver(conn, thread, {mid, text, files, starter}, owner?)

            {outcome, %Commitment{} = row} ->
              visited(thread)
              receipt = Commitment.receipt(row)
              json(conn, %{"session_id" => nil, "outcome" => outcome, "receipt" => receipt})

            {:error, words} ->
              reply(conn, 422, %{error: words})
          end

        _missing ->
          reply(conn, 422, %{error: "Write a message first."})
      end
    end
  end

  defp deliver(conn, thread, {mid, text, files, starter}, owner?) do
    case Delivery.attempt(thread, mid, text, files, starter: starter) do
      {:ok, outcome, id} ->
        if starter == nil, do: visited(thread)
        saved = if owner? and outcome == :ok, do: decided(conn, thread, id, mid, text), else: %{}
        json(conn, Map.merge(saved, %{"session_id" => id, "outcome" => to_string(outcome)}))

      {:error, words, broke} ->
        words = RemoteThread.told(words, thread, Scope.one(conn))
        reply(conn, 422, %{error: words, broke: broke})
    end
  end

  # "start ced-1" to a project's PM is the owner's instruction, recorded here as on the PM's
  # own page and never a message to it (ontic.web.threads.req.linked_owner_words).
  defp instruct(
         conn,
         %Thread{kind: :chat, record: nil, agent: %{id: lead, slug: slug}, project: %{id: id}} =
           thread,
         mid,
         text
       )
       when slug != "chief-of-staff" do
    with %Project{lead_agent_id: ^lead} = project <- Commitment.for_project(id),
         true <- Scope.shared?(conn, project.domain) do
      case Commitment.recorded(id, mid) do
        %Commitment{quote: ^text} = row -> {"duplicate", row}
        _new -> instruct(project, thread, %{by: :owner, id: mid, text: text})
      end
    else
      _none -> :conversation
    end
  end

  defp instruct(_conn, _thread, _mid, _text), do: :conversation

  defp instruct(project, thread, %{id: mid, text: text} = message) do
    source = "/chat/" <> thread.agent.slug

    with {:ok, row} <- OwnerInstruction.apply(project, Map.put(message, :source, source)) do
      Commitment.broadcast(row.project_id)
      Workers.Server.reconcile(row.project_id)
      Delivery.show(thread, mid, text)
      {"ok", row}
    end
  end

  # A plain sentence that decides is saved, as on the thread's own page here.
  defp decided(conn, %Thread{project: %{domain: domain}} = thread, id, mid, text) do
    text = String.trim(text)

    evidence = %{
      "thread" => thread.slug,
      "message" => mid,
      "session" => id,
      "turn" => nil,
      "via" => "message"
    }

    with true <- OnticWeb.ThreadLive.explicit_decision?(text) and Scope.shared?(conn, domain),
         {:ok, receipt} <- Act.decide(thread, text, evidence) do
      %{"saved" => %{"value" => receipt.fact.value, "change" => receipt.change_id}}
    else
      _not_saved -> %{}
    end
  end

  defp decided(_conn, _thread, _id, _mid, _text), do: %{}

  # The owner opened the project to their own words and files, not to files of agents or to
  # starts of its workers.
  defp takes(conn, thread, params) do
    here = Ontic.Instances.name()

    cond do
      not opened?(conn) ->
        :ok

      text(params["starter"]) != nil and
          (params["picture"] != nil or params["attachments"] not in [nil, []]) ->
        reply(conn, 422, %{error: "#{here} takes no files from your machine. Send text only."})

      thread.kind == :worker and Runtime.lookup(thread.key) == nil ->
        reply(conn, 422, %{error: "This worker is not running. Start it again on #{here}."})

      true ->
        :ok
    end
  end

  @doc "Takes one file for the thread's next message: its bytes are the body, its name a parameter."
  def thread_file(conn, %{"slug" => slug, "name" => name}) when is_binary(name) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      stored =
        Body.with_file(conn, fn conn, path ->
          with {:ok, ref} <- Attachments.receive_file(file_scope(thread), path, name),
               do: json(conn, Map.take(ref, [:id, :name, :mime, :width, :height]))
        end)

      with {:error, reason} <- stored,
           do: reply(conn, 422, %{error: Attachments.file_message(reason)})
    end
  end

  def thread_file(conn, _params), do: reply(conn, 422, %{error: "Name the file."})

  defp file_scope(thread), do: Thread.image_scope(thread, Runtime.lookup(thread.key))

  @doc "One attachment of a thread the other machine may see, or its thumbnail."
  def file(conn, %{"id" => id} = params) do
    with true <- Enum.any?([:work, :personal], &(named?(id, &1) and Scope.shared?(conn, &1))),
         {:ok, path, mime} <- attachment(id, params) do
      Piece.send_piece(conn, params, path, mime)
    else
      _none -> reply(conn, 404, %{error: "No such file."})
    end
  end

  # A machine that reads in pieces gets a picture as small as its page shows it.
  defp attachment(id, %{"thumb" => "1", "from" => _}), do: Attachments.small(id)
  defp attachment(id, params), do: Attachments.locate(id, params["thumb"] == "1")

  defp named?(id, domain), do: String.starts_with?(id, "#{domain}-")

  def thread_activity(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      {turn, next} =
        RemoteActivity.look(
          thread,
          text(params["run"]),
          text(params["before"]),
          Scope.reach(conn),
          key_focus(conn)
        )

      # A read that looks on for a turn has the rest already.
      if params["before"],
        do: json(conn, %{"turn" => turn, "next" => next}),
        else:
          json(conn, %{
            "turn" => turn,
            "next" => next,
            "helpers" =>
              RemoteActivity.helpers(thread, &Scope.sessions(conn, &1), Scope.reach(conn)),
            "swarm" => RemoteSwarm.of_thread(thread, Scope.reach(conn)),
            # An Ontic of before the workbench's Lineage lists them in Activity.
            "started" => RemoteActivity.started(thread, Scope.one(conn))
          })
    end
  end

  def thread_source(conn, %{"slug" => slug, "run" => run, "index" => index} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      before = text(params["before"])

      case RemoteActivity.source(thread, run, index, before, Scope.one(conn), key_focus(conn)) do
        nil -> reply(conn, 404, %{error: "There is no such source."})
        excerpt -> json(conn, excerpt)
      end
    end
  end

  # Who started the thread and what it started that is over. The rows of the snapshot say the rest.
  def thread_lineage(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      reach = Scope.reach(conn)
      turn = RemoteActivity.turn(thread, nil, reach)

      native =
        for %{status: status} = item when status != :running <- (turn && turn["subagents"]) || [],
            do: item

      limit = page_size(params["limit"])
      json(conn, Lineage.to_json(lineage_key(thread), limit, reach, native, skip(params["skip"])))
    end
  end

  # The tickets of the thread and the facts about it, for the workbench there.
  def thread_info(conn, %{"slug" => slug}) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      session = RemoteThread.session(thread, Runtime.lookup(thread.key))
      json(conn, Info.to_json(lineage_key(thread), thread, session, Scope.reach(conn)))
    end
  end

  # What the thread used in a period, for Logs there.
  def thread_usage(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      session = RemoteThread.session(thread, Runtime.lookup(thread.key))
      period = ThreadUsage.period(params["period"], Info.began(thread, session))
      json(conn, ThreadUsage.to_json(lineage_key(thread), period, Scope.reach(conn)))
    end
  end

  # What each of some workers and helpers used, only of those the link may know.
  def each_usage(conn, params) do
    keys = String.split(text(params["keys"]) || "", ",", trim: true)
    period = ThreadUsage.period(params["period"], nil)
    json(conn, ThreadUsage.each_json(keys, period, Scope.wide_reach(conn)))
  end

  # What the work on each of some pull requests used, by the sessions the link may know.
  def pull_usage(conn, params) do
    pulls = String.split(text(params["pulls"]) || "", ",", trim: true)
    json(conn, PullPrices.to_json(pulls, Scope.wide_reach(conn)))
  end

  # The tool each of some running conversations is in, only of those the link may know.
  def doing(conn, params) do
    keys = String.split(text(params["keys"]) || "", ",", trim: true)
    json(conn, Lineage.doing_json(keys, Scope.wide_reach(conn)))
  end

  defp lineage_key(%Thread{key: {:session, id}}), do: "helper:" <> id
  defp lineage_key(%Thread{key: key}), do: Tree.key(key)

  defp page_size(text) do
    case Integer.parse(text(text) || "") do
      {n, ""} when n > 0 -> n
      _none -> Ontic.Threads.Lineage.page()
    end
  end

  defp skip(text) do
    case Integer.parse(text(text) || "") do
      {n, ""} when n > 0 -> n
      _none -> 0
    end
  end

  def thread_work(conn, %{"slug" => slug, "id" => id} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug),
         do: json(conn, RemoteActivity.work(thread, id, text(params["kind"])))
  end

  # Which entry of the thread's page opens a turn (ontic.web.threads.req.linked_turn). A turn
  # that is not here and one of a session the link may not see answer the same.
  def thread_turn(conn, %{"slug" => slug, "seq" => seq} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      found =
        with {:ok, seq} <- Turn.parse_seq(seq),
             {:ok, session} <- session_asked(params["session"]),
             do: RemoteThread.turn_entry(thread, seq, session)

      case found do
        {:entry, id} ->
          json(conn, %{entry: id})

        {:session, id} ->
          if Scope.session?(conn, id), do: json(conn, %{session: id}), else: no_turn(conn)

        _none ->
          no_turn(conn)
      end
    end
  end

  defp session_asked(nil), do: {:ok, nil}
  defp session_asked(id), do: Ecto.UUID.cast(id)

  defp no_turn(conn), do: reply(conn, 404, %{error: "This thread has no such turn."})

  def thread_call(conn, %{"slug" => slug, "id" => id} = params) do
    from =
      with "" <> text <- params["from"], {from, ""} when from > 0 <- Integer.parse(text) do
        from
      else
        _start -> 0
      end

    with %Thread{} = thread <- allowed_thread(conn, slug) do
      case RemoteActivity.call(thread, id, Scope.reach(conn), from) do
        nil -> reply(conn, 410, %{error: "gone"})
        call -> json(conn, call)
      end
    end
  end

  # One card of the thread, waiting or settled, for a link to it that the page there does not have.
  # What the link may not see is gone there, as what never was.
  def thread_hold(conn, %{"slug" => slug, "ref" => ref}) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      card =
        if opened?(conn) and not steps?(conn),
          do: RemoteHolds.opened_card(thread, ref, Scope.one(conn)),
          else: RemoteHolds.card(thread, ref, Scope.reach(conn))

      case key_focus(conn) != :none && card do
        %{} = card -> json(conn, %{"entry" => card})
        _none -> reply(conn, 410, %{error: "gone"})
      end
    end
  end

  # What was answered in the thread, the newest first (ontic.web.threads.req.panel_decisions). It has
  # the cards that `thread_hold/2` gives one by one, and says nothing of the others.
  def thread_holds(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      before = with 0 <- skip(params["before"]), do: nil

      cards =
        if opened?(conn) and not steps?(conn),
          do: &RemoteHolds.opened_cards(&1, Scope.one(conn)),
          else: &RemoteHolds.cards(&1, thread, Scope.reach(conn))

      # A link that serves no domain sees no card, so none is read for it.
      if key_focus(conn) == :none,
        do: json(conn, %{"entries" => [], "next" => nil}),
        else: json(conn, Answered.to_json(thread, before, cards))
    end
  end

  # A file that one of those cards names and has no copy of. The link names the card and the place
  # of the file on it, never a path, and hears none.
  def thread_hold_about(conn, %{"slug" => slug, "ref" => ref, "n" => n}) do
    with %Thread{} = thread <- allowed_thread(conn, slug) do
      only = Scope.one(conn)

      with true <- key_focus(conn) != :none,
           %Hold{} = hold <- Thread.hold(thread, ref),
           true <-
             if(opened?(conn),
               do: Scope.opened_hold?(hold, only),
               else: RemoteHolds.card(thread, ref, only) != nil
             ),
           {n, ""} <- Integer.parse(n),
           {:ok, item} <- About.open(hold, n, {:link, only}) do
        if opened?(conn), do: ShownFiles.note_copy(item["id"], only)
        json(conn, %{"item" => Map.delete(item, "path")})
      else
        {:error, words} -> reply(conn, 422, %{error: words})
        _none -> reply(conn, 410, %{error: "gone"})
      end
    end
  end

  # What a tool answered stays in the domains the other machine may see.
  defp allowed_thread(conn, slug) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      if Scope.shared?(conn, Thread.domain(thread)),
        do: thread,
        else: reply(conn, 403, %{error: "This thread is outside the allowed domains."})
    end
  end

  # The picture they drew on at the other machine (ontic.web.shell.req.annotation_send).
  defp picture(thread, %{"name" => name, "png" => png}) when is_binary(name) and is_binary(png) do
    scope = Thread.image_scope(thread, Runtime.lookup(thread.key))

    with {:ok, bytes} <- Base.decode64(png),
         {:ok, "png", _width, _height} <- Attachments.inspect_image(bytes),
         {:ok, ref} <- Attachments.put(scope, bytes, name) do
      [ref]
    else
      _ -> []
    end
  end

  defp picture(_thread, _none), do: []

  def thread_cancel(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      id = session_id(thread.key)
      mid = text(params["message_id"])

      case {Thread.session(id), mid} do
        {_, nil} ->
          reply(conn, 422, %{error: "Choose a queued message."})

        {%Session{domain: domain}, mid} ->
          if Scope.shared?(conn, domain) do
            cancel_message(conn, thread, id, mid)
          else
            reply(conn, 403, %{error: "This session is outside the allowed domains."})
          end

        {nil, mid} ->
          if Scope.shared?(conn, thread.runs[:domain]),
            do: cancel_message(conn, thread, id, mid),
            else: json(conn, %{outcome: "gone"})
      end
    end
  end

  # Its answer can get lost, so the same tap again hears the same.
  defp cancel_message(conn, thread, id, mid) do
    asked = {:cancelled, conn.assigns.peer_name, thread.key, mid}

    with false <- not_theirs?(id, mid),
         {:ok, text} <- Thread.cancel_queued(thread, id, mid) do
      Store.idem_put(asked, text)
      json(conn, %{outcome: "cancelled", text: text})
    else
      _ ->
        case Store.idem_get(asked) do
          nil -> json(conn, %{outcome: "gone"})
          text -> json(conn, %{outcome: "cancelled", text: text})
        end
    end
  end

  # The page there shows the owner's waiting messages alone. An agent's is not theirs to move.
  defp not_theirs?(id, mid) do
    is_binary(id) and is_binary(mid) and
      Repo.exists?(
        from r in Inbox.Row,
          where: r.session_id == ^id and r.message_id == ^mid and r.by != :owner
      )
  end

  def thread_stop(conn, %{"slug" => slug}) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      case Runtime.lookup(thread.key) do
        nil ->
          json(conn, %{"outcome" => "idle"})

        id ->
          _ = Runtime.stop_turn(id)
          left = if steps?(conn), do: RemoteActivity.running(id, Scope.reach(conn)), else: []
          json(conn, %{"outcome" => "stopped", "started" => left})
      end
    end
  end

  def thread_end(conn, %{"slug" => slug}) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      case Runtime.lookup(thread.key) do
        nil ->
          json(conn, %{"outcome" => "idle"})

        id ->
          _ = Runtime.end_session(id)
          json(conn, %{"outcome" => "ended"})
      end
    end
  end

  @doc "Runs one of the thread's acts as its own page here does (ontic.web.threads.req.thread_acts)."
  def thread_act(conn, %{"slug" => slug, "act" => act} = params) do
    with %Thread{} = thread <- allowed_thread(conn, slug),
         false <-
           act == "send_now" and not_theirs?(Runtime.lookup(thread.key), params["message_id"]) do
      case Act.run(thread, act, params, conn.assigns.peer_domains) do
        {:ok, %Ontic.Threads.Thread{} = record} ->
          one = Scope.one(conn)
          saved = Act.json(record, one)
          saved = if opened?(conn), do: RemoteThread.opened_record(saved, :full), else: saved
          json(conn, Map.merge(%{"record" => saved}, was(act, thread.record, one)))

        {:ok, %Ontic.Agents.Agent{} = agent} ->
          json(conn, %{"chat" => Act.chat_json(agent)})

        {:ok, answer} ->
          json(conn, answer)

        {:error, words} ->
          reply(conn, 422, %{error: words})

        :unknown ->
          reply(conn, 404, %{})
      end
    else
      true -> reply(conn, 422, %{error: "That message is no longer queued."})
      %Plug.Conn{} = conn -> conn
    end
  end

  # A row there does not know the name that Undo puts back.
  defp was("suggest_name", %{} = record, one),
    do: %{"was" => record |> Act.json(one) |> Map.take(~w(title title_source))}

  defp was(_act, _record, _one), do: %{}

  # Make this the project's lead (ontic.agents.lead_chat), as the thread's own page here has it.
  def thread_lead(conn, %{"slug" => slug}) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      cond do
        not Scope.shared?(conn, Thread.domain(thread)) ->
          reply(conn, 403, %{error: "This thread is outside the allowed domains."})

        thread.record == nil or thread.record.project_id == nil ->
          reply(conn, 422, %{error: "Only a project's thread can be its PM."})

        true ->
          case Lead.lead_with(thread.record) do
            :ok -> json(conn, %{"outcome" => "leads"})
            {:error, _reason} -> reply(conn, 409, %{error: "The PM could not start there."})
          end
      end
    end
  end

  def thread_permission(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      case params["permission"] do
        value when value in ~w(run_free ask) ->
          permission = String.to_existing_atom(value)

          case save_permission(thread, permission, operator(conn).actor) do
            {:ok, mode} ->
              topic = Thread.topic(thread)
              Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, :switched})
              json(conn, %{"permission" => value, "mode" => mode && to_string(mode)})

            {:error, words} ->
              reply(conn, 422, %{error: words})
          end

        _other ->
          reply(conn, 422, %{error: "Pick Run free or Ask me."})
      end
    end
  end

  def thread_switch(conn, %{"slug" => slug} = params) do
    with %Thread{} = thread <- load_thread(conn, slug) do
      with %Thread{kind: kind, version: %{}} when kind in [:chat, :helper] <- thread,
           {:ok, picked} <- Thread.picked(thread, params),
           :ok <- link_login(conn, picked),
           :ok <- Thread.save_switch(thread, picked, operator(conn).actor) do
        # A helper's session takes the pick itself, and only its next turn starts on it.
        session = if kind == :chat, do: Thread.session(Runtime.lookup(thread.key))
        _ = session && Thread.end_for_switch(session, picked)
        topic = Thread.topic(thread)
        Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, :switched})

        json(conn, %{
          "outcome" => "switched",
          "note" => Ontic.Threads.stays_personal(thread.record)
        })
      else
        {:error, :no_change} -> json(conn, %{"outcome" => "switched"})
        {:error, {_kind, words}} -> reply(conn, 422, %{error: words})
        %Thread{} -> reply(conn, 422, %{error: "Only a chat or a helper can switch its model."})
        :error -> reply(conn, 422, %{error: "Pick a model or effort this machine offers."})
      end
    end
  end

  defp link_login(conn, %{harness: harness, profile: profile}) do
    case Ontic.Domains.link_refusal(Scope.one(conn), {harness, profile}) do
      nil -> :ok
      words -> {:error, {:refused, words}}
    end
  end

  defp session_id({:session, id}), do: id
  defp session_id(key), do: Runtime.lookup(key)

  # Run free saved as their pick here saves it: a project thread's record,
  # a chat agent's definition, a worker's or helper's own row; then the live session
  # takes it at once.
  defp save_permission(%Thread{kind: :chat, record: %{} = record} = thread, permission, actor) do
    case Ontic.Threads.update(record, %{permission: permission}, by: actor) do
      {:ok, _record} -> {:ok, live_mode(thread, permission)}
      {:error, _reason} -> {:error, "Ontic could not save the permission change. Pick again."}
    end
  end

  # Each session of the Operator starts running free, so a pick moves the live one alone and
  # never its definition, until the owner picked how agents run here
  # (ontic.web.shell.req.diagnose_run_free).
  defp save_permission(%Thread{operator?: true} = thread, permission, actor) do
    if Ontic.Safety.AskFirst.picked?() do
      save_definition(thread, permission, actor)
    else
      case live_mode(thread, permission) do
        nil -> {:error, Thread.operator_not_running()}
        mode -> {:ok, mode}
      end
    end
  end

  defp save_permission(%Thread{kind: :chat} = thread, permission, actor),
    do: save_definition(thread, permission, actor)

  defp save_permission(%Thread{kind: :helper, slug: id}, permission, _actor) do
    case Ontic.Helpers.set_permission(id, permission) do
      {:ok, mode} -> {:ok, mode}
      {:error, _reason} -> {:error, "Ontic could not change the permission. Pick again."}
    end
  end

  defp save_permission(%Thread{kind: :worker, ref: ref}, permission, actor) do
    case Ontic.Workers.set_permission(actor, ref, permission) do
      {:ok, mode} -> {:ok, mode}
      {:error, _reason} -> {:error, "Ontic could not change the permission. Pick again."}
    end
  end

  defp save_definition(%Thread{agent: agent} = thread, permission, actor) do
    case Agents.update(actor, agent, %{permission: permission}, agent.version) do
      {:error, {:stale, _n}} ->
        {:error, "Nothing saved. This agent changed since the page loaded. Pick again."}

      {:error, reason} when reason != :no_change ->
        {:error, "Ontic could not save the permission change. Pick again."}

      _saved_or_same ->
        {:ok, live_mode(thread, permission)}
    end
  end

  defp live_mode(thread, permission) do
    with id when is_binary(id) <- Runtime.lookup(thread.key),
         {:ok, mode} <- Ontic.Runtime.Session.set_permission(id, permission) do
      mode
    else
      _none -> nil
    end
  end

  defp load_thread(conn, slug) do
    case Thread.load(slug) do
      %Thread{} = thread -> thread
      nil -> reply(conn, 404, %{error: "No thread is called #{slug} here."})
    end
  end

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _other -> 50
    end
  end

  defp limit(_none), do: 50

  defp turn(value) when is_binary(value) do
    with {n, ""} when n >= 0 <- Integer.parse(value), do: n, else: (_unreadable -> nil)
  end

  defp turn(_none), do: nil

  # A turn as its session counts. What names none reads the newest page, as with no turn.
  defp turn_at(params) do
    with "" <> _ = seq <- params["seq"],
         {:ok, seq} <- Turn.parse_seq(seq),
         {:ok, session} <- session_asked(params["session"]),
         do: {seq, session},
         else: (_none -> nil)
  end

  ## Approvals

  # The build in the id is the one they read, and the updater compares its files
  # with those of the build that waits now. So no digest can be out of date.
  defp decide(_peer, "update_approval", "update-" <> commit, %{"decision" => "approve"}, _) do
    with {:approve, _commit} = action <- Updater.action(%{"ask" => "approve", "commit" => commit}),
         {:ok, _status} <- Machine.run(action) do
      {200, %{outcome: "decided"}}
    else
      nil -> outcome({:error, :gone})
      {:error, reason} -> outcome({:error, {:refused, UpdateComponents.problem(reason)}})
    end
  end

  defp decide(peer, kind, id, %{"decision" => decision} = params, _opened?)
       when decision in ~w(snooze unsnooze) do
    actor = {:owner, "peer:" <> peer}

    with %Row{} = row <- open_row(id) || settled(id),
         true <- to_string(row.kind) == kind || {:error, :wrong_kind},
         %{hold: %Hold{ref: ref}} <- row.data do
      if decision == "snooze",
        do: actor |> Holds.snooze([ref], until(params["until"])) |> outcome(),
        else: actor |> Holds.unsnooze([ref]) |> outcome()
    else
      {:already, _status} -> {200, %{outcome: "already"}}
      %{} -> outcome({:error, :wrong_decision})
      error -> outcome(error)
    end
  end

  # The owner takes back an answer that this machine still holds.
  defp decide(peer, "decision_ask", "decision-" <> ref = id, %{"decision" => "undo"}, _) do
    answered = Attention.state(fleet: false).answered

    if Enum.any?(answered, &(&1.id == id)),
      do: {:owner, "peer:" <> peer} |> Holds.take_back_answer(ref) |> outcome(),
      else: outcome({:error, :decided})
  end

  # The owner takes back a Skip, a Thumbs up, a Confirm or a kept change that they sent from
  # `peer`.
  defp decide(peer, _kind, "item-" <> id, %{"decision" => "undo", "change" => change_id}, _) do
    by = "peer:" <> peer

    with {:ok, id} <- Ecto.UUID.cast(id),
         true <- done_by?(Pending.get(id), change_id),
         %{actor_kind: :owner, actor_id: ^by} <- Repo.get(Ledger.Change, change_id),
         :ok <- Attention.undo(change_id, actor: {:owner, by}) do
      outcome({:ok, :undone})
    else
      {:error, reason} -> outcome({:error, {:refused, Home.message(reason)}})
      _settled_again -> outcome({:error, :settled})
    end
  end

  # They add words to an answer they gave.
  defp decide(peer, "decision_ask", "decision-" <> ref, %{"decision" => "words"} = params, _) do
    note = text(params["note"]) || ""

    {:owner, "peer:" <> peer}
    |> Holds.add_words(ref, note, done?: params["done"] == true)
    |> outcome()
  end

  defp decide(peer, kind, id, params, opened?) do
    actor = {:owner, "peer:" <> peer}
    decision = params["decision"]

    with %Row{} = row <- open_row(id) || settled(id),
         true <- to_string(row.kind) == kind || {:error, :wrong_kind},
         true <- decision in Remote.decisions(row.kind) || {:error, :wrong_decision},
         :ok <- named(row, decision, params),
         :ok <- seen(row, decision, params, opened?),
         :ok <- mcpd_ready(row, decision) do
      done = run(row, decision, actor, peer, params)
      done |> outcome() |> with_undo(row.kind, decision, done)
    else
      {:already, _status} -> {200, %{outcome: "already"}}
      error -> outcome(error)
    end
  end

  # Confirm leaves its digest open, so only the actor of the change says whose it is.
  defp done_by?(%Pending.Item{status: :settled, settled_change_id: id}, id), do: true
  defp done_by?(%Pending.Item{kind: :digest, status: :open}, _id), do: true
  defp done_by?(_item, _id), do: false

  # The change that Undo takes back, for the decisions that show Undo on this machine's own Home.
  defp with_undo({200, body}, _kind, decision, {:ok, %{change_id: id}})
       when decision in ~w(thumbs_up confirm clear),
       do: {200, Map.put(body, :change, id)}

  defp with_undo({200, body}, kind, "settle", {:ok, %{settled_change_id: id}})
       when kind in [:handover, :proposal, :agent_changed, :note],
       do: {200, Map.put(body, :change, id)}

  defp with_undo(reply, _kind, _decision, _done), do: reply

  # A question that was snoozed after the other machine drew it still takes its answer.
  defp open_row(id) do
    state = Attention.state(fleet: false)
    Attention.row(state, id) || Enum.find(state.snoozed, &(&1.id == id))
  end

  # A time it cannot read is one that is over.
  defp until(text) do
    case is_binary(text) && DateTime.from_iso8601(text) do
      {:ok, until, _offset} -> until
      _other -> ~U[1970-01-01 00:00:00Z]
    end
  end

  # A row no longer waiting: settled when its hold or item says so, else gone.
  defp settled("hold-" <> ref), do: hold_settled(ref)
  defp settled("ask-" <> ref), do: hold_settled(ref)
  defp settled("cross-" <> ref), do: hold_settled(ref)
  defp settled("question-" <> ref), do: hold_settled(ref)
  defp settled("decision-" <> ref), do: hold_settled(ref)
  defp settled("routine-prop-" <> ref), do: hold_settled(ref)

  defp settled("item-" <> id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Pending.get(uuid) do
          %{status: :settled} = item ->
            if replaced?(item), do: {:error, :changed}, else: {:already, :settled}

          _other ->
            {:error, :gone}
        end

      :error ->
        {:error, :gone}
    end
  end

  defp settled("bw-" <> _ref = id) do
    from(a in Ontic.Attention.Ack, where: a.kind == :bw, select: a.key)
    |> Repo.all()
    |> Enum.find(&(Ontic.Attention.Bw.row_id(&1) == id))
    |> acked()
  end

  defp settled("quota-" <> id),
    do: acked(Repo.get_by(Ontic.Attention.QuotaAck, key: Ontic.Attention.QuotaAck.turn_key(id)))

  defp settled("stuck-" <> id), do: settled("quota-" <> id)
  defp settled(_id), do: {:error, :gone}

  # A newer list of sources took the place of the one they saw.
  defp replaced?(%{kind: :handover_step, id: id}),
    do: match?(%{^id => %{status: :replaced}}, Sources.lists_for_items([id]))

  defp replaced?(_item), do: false

  defp acked(nil), do: {:error, :gone}
  defp acked(_ack), do: {:already, :settled}

  defp hold_settled(ref) do
    case Holds.get(ref) do
      %Hold{status: status} when status != :pending -> {:already, status}
      %Hold{answer_at: %DateTime{}} -> {:already, :answered}
      _other -> {:error, :gone}
    end
  end

  # A production command takes the short name before anything goes to mcpd.
  defp named(%Row{kind: :card, data: %{card: card}}, "approve", params) do
    name = params["confirm"]

    if Cards.typed_name(card) == nil or (is_binary(name) and String.trim(name) != ""),
      do: :ok,
      else: {:error, :short_name}
  end

  defp named(_row, _decision, _params), do: :ok

  # Deny is safe on any rendering; every other decision needs the digest of
  # the detail they saw to match this row's now.
  # Dismiss on what failed clears one failure, so it must be the one they saw.
  defp seen(%Row{kind: kind}, decision, _params, _)
       when decision in ["deny", "stop_watch"] or
              (decision == "dismiss" and kind in [:question, :decision_ask]),
       do: :ok

  defp seen(row, _decision, params, opened?) do
    seen = if opened?, do: opened_detail(row), else: detail(row)
    if params["digest"] == Remote.digest(seen), do: :ok, else: {:error, :changed}
  end

  @doc """
  What a peer's object needs to draw this machine's waiting row the way
  this machine draws it (ontic.attention.remote_approvals): a hold's
  fields and the payload its object reads, a draft's sign-off (the cited
  facts with their review states, the If lines, the notices and the
  Approve label), or an mcpd card's rendering. A row Home settles carries
  where it opens (ontic.attention.remote_home_actions): a bw ticket's
  `ref`, `board`, `link`, `project_slug` and `marker`, a Slack conversation's
  `link`, `kind` and `marker`, a question's or a quota-ended turn's `chat_slug`, and a
  note's, conflict's, change's or handover's `project_slug` and `path`,
  with `restore` on a change Restore undoes, `skip` on a handover row, the
  `sources` a handover step asks to approve, a `conflict`'s two sides, an
  agent change's `changes`, and the `chat_slug` of the agent a change or a
  note is about. Nil for a row whose object
  needs nothing more than its title. Plain JSON, so its digest
  (`Ontic.Fleet.Remote.digest/1`) reads the same on both machines.
  """
  @spec detail(Row.t()) :: map() | nil
  def detail(%Row{kind: :draft, data: %{hold: %Hold{} = hold} = data} = row) do
    view = Attention.signoff(hold, data[:card], row.who[:name])

    %{
      "hold" => hold_json(hold),
      "signoff" => %{
        "facts" => Enum.map(view.facts, &fact_json/1),
        "approve" => view.approve,
        "if_approve" => view.if_approve,
        # Whether its text can change from there too (ontic.attention.linked_draft_edit).
        "edits" => Draft.edits?(hold),
        "if_deny" => view.if_deny,
        "notices" => view.notices,
        "line" => view.line
      }
    }
  end

  def detail(%Row{kind: kind, data: %{hold: %Hold{} = hold}})
      when kind in [
             :ask,
             :cross_domain,
             :tool_hold,
             :field_change,
             :decision_ask,
             :routine_proposal
           ],
      do: %{"hold" => hold_json(hold)}

  def detail(%Row{kind: :card, data: %{card: %{} = card}}),
    do: %{"card" => Map.take(card, @card_keys)}

  def detail(%Row{kind: :bw, data: %{ticket: ticket} = data}) do
    project = Tickets.board_project(ticket.board)

    compact(%{
      "ref" => ticket.id,
      "board" => Path.basename(ticket.board),
      "link" => ticket.link,
      "project_slug" => project && project.slug,
      "marker" => ticket.marker,
      # Empty when it holds none, so an older release that does not say can be told apart.
      "question" => ticket.question || "",
      "ask" => data.ask? and data.asked_at == nil,
      "asked_at" => data.asked_at && DateTime.to_iso8601(data.asked_at)
    })
  end

  def detail(%Row{kind: :question, data: %{hold: %Hold{} = hold} = data}) do
    base = %{"hold" => hold_json(hold)}

    case data[:path] do
      "/chat/" <> slug -> Map.put(base, "chat_slug", slug)
      _other -> base
    end
  end

  def detail(%Row{kind: :question, data: %{path: "/chat/" <> slug}}),
    do: %{"chat_slug" => slug}

  # A thread can run on a login of the other domain, which no link for one domain may name.
  def detail(%Row{kind: :quota, data: %{session: session, agent: agent}}) do
    login = Ontic.Domains.domain_of({session.harness, session.profile})
    named? = Scope.session_domain(session) == login

    compact(%{
      "chat_slug" => session.thread_id || agent.slug,
      "end_reason" => session.end_reason,
      "harness" => session.harness,
      "profile" => if(named?, do: session.profile),
      "domain" => if(named?, do: login),
      "reset_at" => session.reset_at && DateTime.to_iso8601(session.reset_at)
    })
  end

  # A linked machine shows why it stopped, and takes the buttons from this.
  def detail(%Row{kind: :stuck_session, data: %{session: session, agent: agent} = data}) do
    compact(%{
      "error" => data[:error] || Presence.why(session.end_reason) || "stopped unexpectedly",
      "start" => data[:start?] != false,
      "worker" => session.kind == :worker,
      "chat_slug" => session.thread_id || session.ticket_ref || agent.slug
    })
  end

  def detail(%Row{kind: :failed_routine, data: %{run: run}}),
    do: %{"error" => String.slice(run.error || "", 0, @error), "run" => run.id}

  def detail(%Row{kind: :errored_pr_watch, data: %{pr_watch: watch, error: error} = data}) do
    compact(%{
      "error" => error,
      "link" => "https://github.com/#{watch.repo_slug}/pull/#{watch.pr_number}",
      "chat_slug" => chat_of(data[:path])
    })
  end

  def detail(%Row{kind: :failed_commitment, data: %{error: error} = data}),
    do: compact(%{"error" => error || "", "chat_slug" => chat_of(data[:path])})

  def detail(%Row{kind: :pm_proposal, data: %{proposal: proposal}}) do
    %{
      "title" => proposal.title,
      "outcome" => proposal.outcome,
      "revision" => proposal.revision
    }
  end

  def detail(%Row{kind: :failed_command, data: data}),
    do: command_json(data.routine, %{"run" => data.run, "said" => data.said})

  def detail(%Row{kind: :command_result, data: data}),
    do: command_json(data.routine, %{"said" => data.run})

  def detail(%Row{kind: :eval_change, data: %{waiting: waiting}}) do
    %{
      "part" => waiting.part,
      "version" => waiting.version,
      "changed" => waiting.changed?,
      "tasks" =>
        for %{verdict: v} = task <- waiting.tasks do
          counts = [v.today_passed, v.today_runs, v.changed_passed, v.changed_runs]
          hides = if v.verdict == :no_difference_seen, do: v.could_hide

          %{
            "name" => task.name,
            "experiment" => v.experiment_id,
            "counts" => counts,
            "safe" => task.safe_runs,
            "could_hide" => hides
          }
        end
    }
  end

  def detail(%Row{kind: :paused_watch, data: %{watch: watch, path: path}}) do
    compact(%{
      "watch" => watch |> Map.take(Remote.watch_fields()) |> Jason.encode!() |> Jason.decode!(),
      "chat_slug" => chat_of(path)
    })
  end

  def detail(%Row{kind: kind, data: %{item: item}})
      when kind in [:conflict, :agent_changed, :note, :handover] do
    project = item.project_id && Repo.get(Project, item.project_id)

    compact(%{
      "project_slug" => project && project.slug,
      "path" => if(is_binary(item.refs["path"]), do: item.refs["path"]),
      "restore" => kind == :agent_changed and not is_binary(item.refs["fact_id"]),
      "restart" => kind == :agent_changed and outdated?(item.refs["agent_id"]),
      "skip" => kind == :handover,
      # The thread's own card answers it (ontic.web.threads.req.linked_move).
      "in_thread" => item.kind == :thread_move,
      "waits" => LeftWaiting.item?(item),
      "stays" => kind == :note and Attention.stays?(item),
      "more" => if(LeftWaiting.item?(item), do: item.refs["more"]),
      "sources" => sources_json(item),
      "conflict" => conflict_json(item),
      "changes" => changes_json(item),
      "chat_slug" => if(kind in [:agent_changed, :note], do: item_chat(item))
    })
  end

  # A digest with no routine facts has nothing to confirm, and one of a project without a
  # handover has no tab that shows it.
  def detail(%Row{kind: :digest, data: %{item: item}}) do
    project = item.project_id && Repo.get(Project, item.project_id)

    routine =
      with %{facts: [_ | _] = facts, held: held} <- Attention.routine_facts(item),
           do: %{"n" => length(facts), "held" => Map.new(held, &named/1)},
           else: (_none -> nil)

    compact(%{
      "project_slug" => if(project && Handover.handover?(project), do: project.slug),
      "routine" => routine
    })
  end

  def detail(%Row{kind: :proposal, data: %{item: %{refs: %{"scribe_proposal" => _}} = item}}),
    do: ScribeNote.detail(item)

  # It takes Skip here, and `adds` names the button. A machine on an older Ontic says neither.
  def detail(%Row{kind: :proposal, data: %{item: %{refs: refs}}}),
    do: compact(%{"skip" => true, "adds" => Enum.find(~w(link_kind_key kind_key), &refs[&1])})

  def detail(%Row{kind: kind, data: %{update: update}})
      when kind in [:update_approval, :update_failed],
      do: update |> Jason.encode!() |> Jason.decode!()

  def detail(%Row{data: %{hold: %Hold{} = hold}}), do: %{"hold" => hold_json(hold)}

  def detail(_row), do: nil

  @doc """
  `detail/1` for a row of a project the owner opened to a link with one domain. A tool hold
  names no server there, so its card offers no Allow in this thread
  (ontic.runtime.own_servers.linked), and what a question shows goes without its paths.
  """
  @spec opened_detail(Row.t()) :: map() | nil
  def opened_detail(row) do
    case detail(row) do
      %{"hold" => %{"payload" => %{"own_server" => _}}} = detail ->
        update_in(detail, ["hold", "payload"], &Map.delete(&1, "own_server"))

      # Such a link has no terminals, so its card is as that of any command.
      %{"hold" => %{"payload" => %{"terminal" => _}}} = detail ->
        update_in(detail, ["hold", "payload"], &Map.drop(&1, ~w(terminal terminal_title)))

      # A limit counts for the whole machine, so it is raised there alone.
      %{"hold" => %{"payload" => %{"soft_limit" => _, "offers" => [_ | _]}}} = detail ->
        update_in(detail, ["hold", "payload", "offers"], &List.delete(&1, "raise_limit"))

      # Its text changes on this machine alone.
      %{"signoff" => %{"edits" => true}} = detail ->
        put_in(detail, ["signoff", "edits"], false)

      %{"hold" => %{"payload" => %{"about" => [_ | _] = about} = payload} = hold} = detail ->
        words = Jason.encode!(%{hold | "payload" => Map.delete(payload, "about")})
        put_in(detail, ["hold", "payload", "about"], About.opened(about, words))

      detail ->
        detail
    end
  end

  defp named({why, count}), do: {to_string(why), count}

  defp outdated?(agent_id) when is_binary(agent_id),
    do: agent_id in Runtime.outdated_agents([agent_id])

  defp outdated?(_none), do: false

  defp sources_json(%{kind: :handover_step, id: id, refs: %{"step" => "sources"}}) do
    with %{^id => list} <- Sources.lists_for_items([id]),
         do: Enum.map(list.sources, &Map.take(&1, ~w(kind name reason))),
         else: (_none -> nil)
  end

  defp sources_json(_item), do: nil

  defp conflict_json(%{kind: :conflict, refs: %{"conflict_id" => id}}) do
    if conflict = Attention.conflict(id) do
      %{
        "label" => conflict.label,
        "draft" => conflict.draft,
        "sides" =>
          for side <- conflict.sides do
            %{
              "key" => side.key,
              "value" => Attention.value(side.fact),
              "source" => side.source,
              "at" => DateTime.to_iso8601(side.at),
              "added" => DateTime.to_iso8601(side.fact.inserted_at),
              "review" => FactComponents.review_label(side.fact, nil)
            }
          end
      }
    end
  end

  defp conflict_json(_item), do: nil

  defp changes_json(item) do
    case Pending.changes(item) do
      [] -> nil
      changes -> for c <- changes, do: %{"label" => c.label, "from" => c.from, "to" => c.to}
    end
  end

  # The chat of the agent an item is about, or the thread it names.
  defp item_chat(%{refs: %{"thread_id" => id}}) when is_binary(id), do: id

  defp item_chat(%{refs: refs, agent_id: agent_id}) do
    case Agents.get(refs["agent_id"] || agent_id) do
      %{archived_at: nil, slug: slug} -> slug
      _gone -> nil
    end
  end

  defp chat_of("/chat/" <> slug), do: slug
  defp chat_of(_path), do: nil

  # No script, no folder, and no name of an agent, which can be of the other domain.
  defp command_json(routine, runs) do
    {routine_fields, run_fields} = Remote.command_fields()

    runs =
      Map.new(runs, fn {key, run} ->
        {key, run && run |> Run.unnamed() |> Map.take(run_fields)}
      end)

    runs
    |> Map.put("routine", Map.take(routine, routine_fields))
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> value in [nil, false] end)

  @doc false
  def hold_json(hold) do
    %{
      "ref" => hold.ref,
      "kind" => to_string(hold.kind),
      "tool" => hold.tool,
      "target" => hold.target,
      "class" => hold.class && to_string(hold.class),
      "payload" =>
        (hold.payload || %{})
        |> Map.take(payload_keys(hold.kind))
        |> named_board()
        |> names_only(),
      "inserted_at" => hold.inserted_at && DateTime.to_iso8601(hold.inserted_at)
    }
    |> then(&if hold.kind == :draft, do: Map.put(&1, "revision", hold.revision), else: &1)
  end

  # The board of a decision's ticket by its folder's name, as a flagged ticket names it.
  defp named_board(%{"ticket" => %{"board" => board}} = payload),
    do: put_in(payload, ["ticket", "board"], Path.basename(board))

  defp named_board(payload), do: payload

  # No value of a command's environment crosses, only the names.
  defp names_only(%{"environment" => text} = payload) when is_binary(text),
    do: %{payload | "environment" => Environment.names(text)}

  defp names_only(payload), do: payload

  defp payload_keys(:draft), do: @draft_keys
  defp payload_keys(:decision_ask), do: @decision_keys
  defp payload_keys(:routine_proposal), do: @routine_keys
  defp payload_keys(_kind), do: @payload_keys

  defp fact_json(fact) do
    %{
      "ref" => fact.ref,
      "statement" => Attention.statement(fact),
      "label" => FactComponents.review_label(fact, nil),
      "unreviewed" => Attention.unreviewed?(fact),
      "marks" => fact |> FactComponents.marks() |> Enum.map(&to_string/1)
    }
  end

  # A No to a draft needs no mcpd: the hold is Ontic's own.
  defp mcpd_ready(%Row{kind: :draft}, "deny"), do: :ok

  defp mcpd_ready(%Row{kind: kind}, _decision) when kind in [:card, :draft] do
    if match?(:ok, Poller.status()), do: :ok, else: {:error, :no_mcpd}
  end

  defp mcpd_ready(_row, _decision), do: :ok

  # mcpd records who decided a card by name; the ledger records the actor.
  defp run(%Row{kind: kind, data: %{hold: hold}}, decision, actor, _peer, params)
       when kind in [:ask, :cross_domain] do
    case decision do
      "deny" -> Holds.deny(actor, hold.ref, params["note"])
      "allow_session" -> Holds.approve(actor, hold.ref, scope: :session, note: params["note"])
      "allow_once" -> Holds.approve(actor, hold.ref, scope: :once, note: params["note"])
      "raise_limit" -> Holds.approve(actor, hold.ref, scope: :permanent, note: params["note"])
    end
  end

  defp run(%Row{kind: kind, data: %{hold: hold}}, decision, actor, _peer, params)
       when kind in [:tool_hold, :field_change] do
    case decision do
      "deny" -> Holds.deny(actor, hold.ref, params["note"])
      "allow_session" -> Holds.approve(actor, hold.ref, scope: :session, note: params["note"])
      "approve" -> Holds.approve(actor, hold.ref, note: params["note"])
    end
  end

  defp run(%Row{kind: :question, data: %{hold: hold}}, decision, actor, _peer, params) do
    case decision do
      "dismiss" ->
        Holds.dismiss_question(actor, hold.ref, note: params["note"])

      "answer" ->
        case params["answers"] do
          %{} = answers -> Holds.answer_question(actor, hold.ref, answers)
          _missing -> {:error, :unanswered}
        end
    end
  end

  defp run(%Row{kind: :decision_ask, data: %{hold: hold}}, "decide", actor, _peer, params) do
    options = ThreadTrustComponents.normalize_decision_options(hold.payload["options"])

    # No choice, and the note is the answer.
    if params["choice"] in ["", nil] or Enum.any?(options, &(&1.label == params["choice"])),
      do:
        Holds.answer_decision(hold.ref, params["choice"], params["note"],
          actor: actor,
          runs: text(params["runs"])
        ),
      else: {:error, :wrong_decision}
  end

  defp run(%Row{kind: :decision_ask, data: %{hold: hold}}, "dismiss", actor, _peer, params),
    do: Holds.deny(actor, hold.ref, params["note"])

  defp run(%Row{kind: :routine_proposal, data: %{hold: hold}}, decision, actor, _peer, params) do
    case decision do
      "deny" ->
        Holds.deny(actor, hold.ref, params["note"])

      "approve" ->
        Holds.approve(actor, hold.ref, run_now: params["run_now"] == true, note: params["note"])
    end
  end

  defp run(%Row{kind: :draft, data: %{hold: hold, card: card}}, decision, _actor, peer, params) do
    # The other machine gives up after 5 seconds, so the wait for a changed draft's card is shorter.
    opts = [card: card, card_wait: 3_000] ++ Home.approval(params)

    case decision do
      "deny" ->
        Attention.deny_draft(hold.ref, mcpd_actor(peer), opts[:note])

      "approve" ->
        with {:ok, :submitted} <- Attention.approve_draft(hold.ref, mcpd_actor(peer), opts),
             do: {:error, {:refused, "mcpd has the draft now. Approve it once more."}}
    end
  end

  defp run(%Row{kind: :card, data: %{card: card}}, decision, _actor, peer, params) do
    case decision do
      "deny" -> Attention.deny_card(card, mcpd_actor(peer))
      "approve" -> Attention.approve_card(card, mcpd_actor(peer), params["confirm"])
    end
  end

  defp run(%Row{kind: kind, data: %{item: item}}, "thumbs_up", actor, _peer, _params)
       when kind in [:report, :digest],
       do: Attention.thumbs_up(item.id, actor: actor)

  # The other machine's Clear stale. It confirms no fact, and takes only what is old here.
  defp run(%Row{} = row, "clear", actor, _peer, _params),
    do: Attention.batch_clear_stale([row], actor: actor)

  defp run(%Row{kind: :digest, data: %{item: item}}, "confirm", actor, _peer, _params),
    do: Attention.confirm_routine(item.id, actor: actor)

  defp run(
         %Row{kind: :proposal, data: %{item: %{refs: %{"scribe_proposal" => _}}}} = row,
         decision,
         actor,
         _peer,
         _params
       ),
       do: ScribeNote.decide(row, decision, actor)

  defp run(%Row{kind: :proposal, data: %{item: item}}, "settle", actor, _peer, _params),
    do: Attention.skip(item.id, actor: actor)

  defp run(%Row{kind: :proposal, data: %{item: item}}, "approve", actor, _peer, params) do
    domain = if params["domain"] == "work", do: :work, else: :personal
    Attention.approve_proposal(item.id, domain, actor: actor)
  end

  defp run(%Row{kind: kind} = row, "mark_handled", actor, _peer, _params)
       when kind in [:bw, :quota, :update_failed, :stuck_session],
       do: Attention.ack(row, actor: actor)

  defp run(%Row{kind: :bw} = row, "remove_flag", actor, _peer, _params),
    do: Attention.remove_flag(row, actor: actor)

  defp run(%Row{kind: :bw} = row, "ask_question", actor, _peer, _params) do
    with {:error, :asked} <- Attention.ask_question(row, actor: actor), do: {:error, :settled}
  end

  defp run(%Row{kind: :failed_routine} = row, "dismiss", actor, _peer, _params),
    do: Attention.ack(row, actor: actor)

  defp run(%Row{kind: :failed_routine, data: %{schedule: schedule}}, "run", _actor, _peer, _),
    do: Schedules.run_now(schedule)

  # A watch that ended or runs again since is settled.
  defp run(%Row{kind: :paused_watch, data: %{watch: watch}}, "keep_watch", _actor, _peer, _) do
    with {:error, _why} <- WatchReaper.keep(watch.id),
         do: {:error, :settled},
         else: (:ok -> {:ok, watch})
  end

  defp run(%Row{kind: :paused_watch, data: %{watch: watch}}, "stop_watch", _actor, _peer, _) do
    with {:error, :not_active} <- Watches.cancel_by_owner(watch.id), do: {:error, :settled}
  end

  defp run(%Row{kind: :errored_pr_watch, data: %{pr_watch: watch}}, "stop_watch", _, _, _) do
    with {:error, :not_active} <- PrWatcher.stop(watch.id), do: {:error, :settled}
  end

  defp run(%Row{kind: :failed_command, data: %{routine: %{id: id}}}, "run", _, _, _) do
    with %{deleted_at: nil} = routine <- CommandRoutines.get(id),
         {:error, {:running, _run}} <- CommandRoutines.run_now(routine, :owner) do
      {:error, {:refused, "It is running now."}}
    else
      {_ok_or_error, _what} = answer -> answer
      _deleted -> {:error, :settled}
    end
  end

  # A failure carries the text that waits, so putting it away takes both.
  defp run(%Row{kind: :failed_command, data: data} = row, "dismiss", _, _, _) do
    :ok = CommandRoutines.dismiss_failure(data.routine.id)
    if data.said, do: :ok = CommandRoutines.dismiss_result(data.said.id)
    {:ok, row}
  end

  defp run(%Row{kind: :command_result, data: %{run: run}} = row, "dismiss", _, _, _) do
    :ok = CommandRoutines.dismiss_result(run.id)
    {:ok, row}
  end

  defp run(%Row{kind: :failed_command, data: %{said: %{id: id}}}, "send_again", _, _, _),
    do: CommandRoutines.send_again(id)

  defp run(%Row{kind: :command_result, data: %{run: run}}, "send_again", _, _, _),
    do: CommandRoutines.send_again(run.id)

  defp run(%Row{kind: :failed_commitment, data: %{commitment: %{id: id}}}, "retry", _, _, _) do
    with {:error, :not_found} <- Commitment.retry_commitment(id), do: {:error, :gone}
  end

  defp run(
         %Row{kind: :failed_commitment, data: %{commitment: %{id: id}}} = row,
         "dismiss",
         _,
         _,
         _
       ) do
    with :ok <- Commitment.dismiss(id), do: {:ok, row}
  end

  defp run(
         %Row{kind: :pm_proposal, data: %{project: %Project{} = project} = data},
         decision,
         _,
         _,
         _
       )
       when decision in ["approve", "dismiss"] do
    what = if decision == "approve", do: :accept, else: :dismiss

    case Proposal.decide(project, data.proposal.id, what) do
      {:error, why} when is_binary(why) ->
        {:error, {:refused, why}}

      answer ->
        if what == :accept, do: Workers.Server.reconcile(project.id)
        answer
    end
  end

  defp run(%Row{kind: :eval_change, data: %{waiting: %{change: change}}}, "save", _, _, _) do
    with {:error, :text_changed} <- Sweeps.save(change) do
      {:error,
       {:refused, "The instructions changed since this was tested, so it can't be saved."}}
    end
  end

  defp run(%Row{kind: :eval_change, data: %{waiting: %{change: change}}}, "skip", _, _, _),
    do: Sweeps.skip(change)

  defp run(%Row{kind: :handover, data: %{item: item}}, "approve", actor, _peer, _params) do
    if item.kind == :handover_step and item.refs["step"] == "sources",
      do: Attention.approve_sources(item.id, actor: actor),
      else: {:error, :wrong_decision}
  end

  # The thread's own card answers an ask to move it, so Got it would drop the ask unanswered.
  defp run(%Row{data: %{item: %{kind: :thread_move}}}, "settle", _actor, _peer, _params) do
    {:error, {:refused, "Open the thread on #{Ontic.Instances.name()} to answer this."}}
  end

  defp run(%Row{kind: :conflict, data: %{item: item}}, "keep", actor, _peer, params) do
    case params["choice"] do
      keep when keep in ~w(a b both) ->
        Attention.resolve_conflict(item.id, String.to_existing_atom(keep), actor: actor)

      _other ->
        {:error, :wrong_decision}
    end
  end

  defp run(%Row{kind: :conflict, data: %{item: item}}, "combine", actor, _peer, params) do
    if is_binary(params["note"]),
      do: Attention.combine_conflict(item.id, params["note"], actor: actor),
      else: {:error, :wrong_decision}
  end

  defp run(%Row{kind: :handover, data: %{item: item}}, "settle", actor, _peer, _params),
    do: Attention.skip(item.id, actor: actor)

  defp run(%Row{data: %{item: item}}, "settle", actor, _peer, _params),
    do: Attention.settle(item.id, actor: actor)

  defp run(%Row{kind: :agent_changed, data: %{item: item}}, "restore", actor, _peer, _params),
    do: Attention.agent_change(item.id, :restore, actor: actor)

  defp run(%Row{kind: :agent_changed, data: %{item: item}}, "restart", _actor, _peer, _params) do
    case Runtime.restart_outdated(item.refs["agent_id"]) do
      0 -> {:error, {:refused, "No sessions need a restart."}}
      n -> {:ok, n}
    end
  end

  defp mcpd_actor(peer), do: "ontic-peer-" <> peer

  # "kept" tells a machine that knows it that the answer can still be taken back.
  # An older one reads every outcome but "already" as decided.
  defp outcome({:ok, %Hold{answer_at: %DateTime{}}}) do
    :ok = Attention.broadcast()
    {200, %{outcome: "kept"}}
  end

  defp outcome({:ok, _result}) do
    :ok = Attention.broadcast()
    {200, %{outcome: "decided"}}
  end

  defp outcome({:error, reason})
       when reason in [:decided, :settled] or (is_tuple(reason) and elem(reason, 0) == :decided),
       do: {200, %{outcome: "already"}}

  defp outcome({:error, :gone}), do: {410, %{error: "gone"}}
  defp outcome({:error, :short_name}), do: {422, %{error: "short_name"}}
  defp outcome({:error, :no_mcpd}), do: {409, %{error: "no_mcpd"}}

  defp outcome({:error, :changed}),
    do: {409, %{error: Remote.changed_words()}}

  defp outcome({:error, reason}) when reason in [:words_left, :card_differs, :already_approved],
    do: {409, %{error: Home.message(reason)}}

  defp outcome({:error, :blank}),
    do: {422, %{error: "Write the combined value first, or Cancel."}}

  defp outcome({:error, :wrong_kind}),
    do: {422, %{error: "That item changed kind. Open it again."}}

  defp outcome({:error, :not_offered}),
    do: {422, %{error: "You can’t approve this for the session. Choose Allow once or Deny."}}

  defp outcome({:error, :wrong_decision}),
    do: {422, %{error: "That decision does not fit this item."}}

  defp outcome({:error, :no_pm}), do: {409, %{error: "There is no PM to ask."}}

  defp outcome({:error, :unanswered}),
    do: {422, %{error: "Answer every question before sending."}}

  defp outcome({:error, {:refused, text}}) when is_binary(text), do: {409, %{error: text}}
  defp outcome({:error, {:refused, _code, text}}), do: {409, %{error: "mcpd refused it: #{text}"}}
  defp outcome({:error, {:failing, text}}), do: {409, %{error: "mcpd did not answer: #{text}"}}

  defp outcome({:error, %Ecto.Changeset{} = changeset}),
    do: {409, %{error: ObjectComponents.approval_failed(changeset)}}

  defp outcome({:error, :draining}),
    do: {409, %{error: "Ontic is updating. Try again after the update."}}

  defp outcome({:error, :not_live}),
    do: {409, %{error: "Its session did not answer in time. Try again in a moment."}}

  defp outcome({:error, reason}) do
    Logger.warning("peer operator decision changed nothing: #{inspect(reason)}")
    {409, %{error: "Nothing changed. Open it on that machine to see why."}}
  end
end
