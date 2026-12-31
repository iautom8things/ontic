defmodule OnticWeb.Peer.ReadController do
  @moduledoc """
  What this machine tells a peer about itself, on the agent endpoint
  behind `OnticWeb.Peer.PeerAuth` with the operator scope only
  (ontic.access.req.peer_read_api). Every route reads; none writes.

    * `GET /peer/v1/snapshot` - what waits on the owner here, the agents'
      states, the workers and what this machine can do, from local rows
      only, at most 256 KiB. Waiting items are never cut; when the rest
      runs over, the pull request watches that ended go first, then the
      finished workers (`fit/2`), and `truncated` counts what was cut. `rest`
      names the pages that hold it.
      Each agent and worker carries a stable `key`
      (`chat:<agent id>`, `thread:<thread id>` or `worker:<ticket ref>`)
      and each row its `domain` (`work`, `personal` or null when it has
      none), and each agent whether it is `open`, so the reading machine
      lists its idle threads as its own. `?domains=work` or `?domains=personal` leaves out the other
      domain's rows, so a machine under that focus holds none of them
      (ontic.domains.req.peer_domains). Its capabilities name the shared
      skills and the mcpd mounts, leaving out the mounts that serve only
      the other domain when the reading machine's key serves one. `updates` says
      whether the reading machine may update this one, and
      `home_actions` says it takes Mark handled, Settle and Restore on
      the rows Home settles (ontic.attention.remote_home_actions).
      `leads` lists the open projects of the domains the key serves, each
      with its repository and the conversation that leads it, and is never cut.
      With `?shared=1` a machine whose link serves one domain also gets what the owner opened
      to it, each marked `shared` (ontic.access.req.shared_project).
      With `?older=1` the workers and pull request watches that ended before the last day, or
      before the last 20 that ended, come in the pages of `rest`.
      `silent` names the sources Home here cannot read (`mcpd`, `bw`, `records`), each with
      `partial` when some of it answered. A link for one domain hears of its own boards only.
      `put_away` counts the settled and the snoozed threads, whose rows
      `GET /peer/v1/operator/rows` answers when asked.
    * `GET /peer/v1/snapshot/rest/:page` - one of those pages (`Ontic.Fleet.SnapshotRest`), with
      the parameters of the snapshot and for the same key. 404 when something changed since.
    * `GET /peer/v1/events` - server-sent events: `ready` when the stream
      opens, then `invalidate` at most every 200 ms after a local change
      on attention, threads, workers or the host catalog (with `step` in its data when
      nothing changed but what a worker does), and for this
      machine's CPU load when its band changes or at most every 30 s,
      `outbox` at once when an agent
      here queues a message for the reading machine
      (`Ontic.Fleet.Outbox`), `artifacts` and `tickets` when some here changed, `ask` with a question for the reading machine
      when it named the kind in `?asks=` (`Ontic.Fleet.Line`, which also keeps
      the reader's `?operator=`), `database` when
      this machine's database is gone or back (`Ontic.Repo.Watch`), and a comment
      heartbeat every 15 s. It
      never listens on `fleet`, so a peer's own updates never come back
      to it.
    * `GET /peer/v1/projects/:slug` and `GET /peer/v1/tickets/:ref` (a lookup on the
      listed boards that opens nothing). `OnticWeb.Peer.SessionController` answers for a session.
    * `GET /peer/v1/messages?q=` - what was said here in the last 30 days
      (`Ontic.Search.Transcripts`), of the domains the reading machine's
      key serves only, for the palette there. It reads for 2.5 seconds. `left` says
      how many conversations are not read yet, and `next` is the `from=` that
      reads on. A call with the `reader=` of one that still reads ends that one.
  """
  use OnticWeb, :controller

  import Ecto.Query, only: [from: 1, from: 2]

  alias Ontic.{Attention, HostCatalog, Instances, Projects, PrWatcher, Repo, Workers, Worktrees}
  alias Ontic.Agents.{Agent, Icon, Presence}
  alias Ontic.Cards.{Asks, Place}

  alias Ontic.Fleet.{
    FactSync,
    Line,
    MachineNames,
    Manager,
    Outbox,
    Peer,
    Remote,
    SnapshotPolls,
    SnapshotRest,
    Store
  }

  alias Ontic.Flows.{Gist, Run, Step}
  alias Ontic.Harness.Models
  alias Ontic.Holds.Hold
  alias Ontic.Mcpd.Poller
  alias Ontic.Ops.{Capacity, HostLoad, HostTelemetry}
  alias Ontic.Projects.{Lead, LeadPin, Project, Repository, Shared}
  alias Ontic.Repo.Watch
  alias Ontic.Threads.{Thread, Tree}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Machines, Worker}
  alias OnticWeb.{DomainFocus, FlowView, ThreadGuard, WorkerComponents}

  alias OnticWeb.Peer.{
    LoadNews,
    OperatorController,
    PutAway,
    Scope,
    ScribeNote,
    SnapshotCache,
    SnapshotNews
  }

  @coalesce_ms 200
  @artifacts_ms 500
  # An agent that files tickets changes many in a row, and a page there reads the list for each.
  @tickets_ms 2_000
  @heartbeat_ms to_timeout(second: 15)
  @load_ms to_timeout(second: 30)
  # It can travel inside another header (`Ontic.Fleet.LineRequest`), which holds 10 KB in Base64. A
  # machine with more to say sends its whole snapshot.
  @now_bytes 6_000
  # What a worker does now moves with each of its steps.
  @activity_ms 1_500
  @off_threads 200
  @finished ~w(merged stopped ended ended_early failed)
  @ended_watches ~w(merged closed stopped)
  # What ended goes out in pages after this, or after so many that ended later.
  @recent_seconds 86_400
  @recent 20
  # Without these a reader takes the row for one of an older Ontic.
  @always_said ~w(open lead)
  # Room for the counts under `truncated`, which grow while rows go.
  @count_room 100
  @ended_pr_window_seconds 7 * 86_400
  @safe_merge_states ~w(clean dirty blocked behind unstable has_hooks unknown draft)

  @typedoc "The rows that a snapshot does not hold, by list."
  @type left :: %{String.t() => [map()]}

  ## Snapshot

  def snapshot(conn, params) do
    {hash, polls, still, _pages, parts} = conn |> whose(params) |> shared_build()
    now = Map.put(load_json(), "at", DateTime.utc_now())

    # An older Ontic does not know the polls, so for it they are a change like any other.
    {tag, said} =
      if params["polls"] == "1",
        do: {hash, Map.put(now, "polls", polls)},
        else: {hash <> "-" <> digest(polls), now}

    # A weak tag, as the web server compresses no answer with a strong one.
    etag = ~s(W/"#{tag}")
    said = Jason.encode!(said)
    conn = put_resp_header(conn, "etag", etag)

    # What moves by the second is no part of the tag, so an answer with no body says it.
    if etag in get_req_header(conn, "if-none-match") and byte_size(said) <= @now_bytes do
      SnapshotNews.read(conn.assigns[:peer_name], :same)
      conn |> put_resp_header("x-ontic-now", said) |> send_resp(304, "")
    else
      SnapshotNews.read(conn.assigns[:peer_name], {parts, byte_size(still)})
      conn |> put_resp_content_type("application/json") |> send_resp(200, whole(now, still))
    end
  end

  # The build can be older than its answer, and what moves is as of now.
  @doc false
  def whole(now, "{" <> still) do
    now = Jason.encode!(now)
    # Its own brace alone: the last field can end in one too.
    [binary_part(now, 0, byte_size(now) - 1), ",", still]
  end

  @doc "A page of what a snapshot for this key left out."
  def rest(conn, %{"page" => name} = params) do
    whose = whose(conn, params)

    if json = SnapshotCache.page(whose, name) || built_page(whose, name),
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, json),
      else: not_found(conn, "That page is not here any more.")
  end

  defp built_page(whose, name) do
    {_hash, _polls, _still, pages, _parts} = shared_build(whose)
    with {_name, json} <- List.keyfind(pages, name, 0), do: json
  end

  # What a reader may see. One build, and the pages of it, are for the same of these alone.
  defp whose(conn, params) do
    key_focus = key_focus(conn.assigns[:peer_domains])
    # An older Ontic would draw what is shared with buttons that are refused here.
    shared? = params["shared"] == "1"
    older? = params["older"] == "1"
    manages? = Scope.manages?(conn)

    shared? =
      if shared? and match?({:opened, _}, Scope.wide_reach(conn)), do: :full, else: shared?

    now = {projects_now(key_focus), machines_json(key_focus)}
    {focus(params["domains"]), key_focus, shared?, manages?, older?, now}
  end

  defp shared_build({focus, key_focus, shared?, manages?, older?, _now} = whose) do
    SnapshotCache.fetch(whose, fn ->
      {_hash, _polls, _still, pages, _parts} =
        built =
        DateTime.utc_now()
        |> build_snapshot(focus, key_focus, shared?, manages?)
        |> older_apart(older?)
        |> split(Peer.snapshot_max())
        |> encoded()

      SnapshotCache.keep_pages(whose, pages)
      built
    end)
  end

  defp encoded({snapshot, left}) do
    pages = SnapshotRest.pages(left)

    snapshot =
      if pages == [], do: snapshot, else: Map.put(snapshot, "rest", Enum.map(pages, &elem(&1, 0)))

    still = Map.drop(snapshot, Peer.moving())
    {polls, settled} = SnapshotPolls.split(still)
    {digest(settled), polls, Jason.encode!(still), pages, SnapshotNews.parts(settled)}
  end

  defp digest(term),
    do: :sha256 |> :crypto.hash(Jason.encode_to_iodata!(term)) |> Base.encode16(case: :lower)

  # Which projects are open and what the owner shares, read for each request. So what was
  # closed is in no shared build, whether an event told of it or not.
  defp projects_now(key_focus) do
    projects =
      Repo.all(
        from p in Project, order_by: p.slug, select: {p.id, p.slug, p.domain, p.archived_at}
      )

    one = if key_focus in [:work, :personal], do: key_focus
    :crypto.hash(:sha256, :erlang.term_to_binary({projects, Shared.with_link(one)}))
  end

  # What this machine calls each machine (ontic.access.req.machine_names). A link with no domain
  # learns none.
  defp machines_json(:none), do: %{}
  defp machines_json(one) when one in [:work, :personal], do: MachineNames.json(one)
  defp machines_json(_both), do: MachineNames.json(nil)

  # The focus a `domains` parameter asks for: one domain, else everything.
  defp focus(domains) when is_binary(domains) do
    case String.split(domains, ",", trim: true) do
      ["work"] -> :work
      ["personal"] -> :personal
      _both_or_neither -> :all
    end
  end

  defp focus(_none), do: :all

  @doc """
  The domains the reading machine's key serves: both, one, or none when
  peers.json does not list it or cannot be read. A work-only machine never
  learns the names of personal mounts, whatever it asks for, and a machine
  Ontic cannot place learns none.
  """
  @spec key_focus([atom()] | nil) :: DomainFocus.focus() | :none
  def key_focus(domains) when is_list(domains) do
    case {:work in domains, :personal in domains} do
      {true, true} -> :all
      {true, false} -> :work
      {false, true} -> :personal
      {false, false} -> :none
    end
  end

  def key_focus(_unknown), do: :none

  @doc """
  This machine's snapshot before it is fitted to the size cap, its rows
  under `focus`: everything under All, else the rows of the focused
  domain and the rows with none. Its capabilities name the shared skills
  and the mcpd mounts from the host catalog's last scan, the mounts only
  those that serve `key_focus`, the one domain the reading machine's key
  serves (`Ontic.HostCatalog.Mcp.serves?/3`). Each list is null until the
  catalog has scanned it cleanly, and the mounts are null for a key that
  serves no domain (`:none`), so the reading machine marks nothing missing
  from a list it never got.
  """
  @spec build_snapshot(
          DateTime.t(),
          DomainFocus.focus(),
          DomainFocus.focus() | :none,
          boolean() | :full,
          boolean() | nil
        ) :: map()
  def build_snapshot(
        now \\ DateTime.utc_now(),
        focus \\ :all,
        key_focus \\ :all,
        shared? \\ false,
        manages? \\ nil
      ) do
    attention = Attention.state(now: now, fleet: false, open_threads: true)
    # A flagged ticket travels with what waits, so an older release still shows it.
    rows = for row <- attention.rows ++ attention.flagged, local?(row), do: row
    away = attention.snoozed
    answered = attention.answered
    views = Workers.list(nil, now)

    lookup =
      DomainFocus.lookup(
        sessions: DomainFocus.row_sessions(rows ++ away ++ answered),
        boards: Enum.any?(rows, &(&1.kind == :bw))
      )

    # A link with one domain gets nothing that has none (`OnticWeb.Peer.Scope`).
    one = if key_focus in [:work, :personal], do: key_focus
    # One with no domain learns that this machine is there and what its Ontic can do.
    seen? = key_focus != :none

    # The projects of the other domain that the owner opened to it (ontic.access.req.shared_project).
    opened = Shared.with_link(if shared? != false and focus in [:all, other(one)], do: one)

    # What waits here and is not listed there does not read Waiting on you there either.
    unseen = if one, do: Scope.unseen(one), else: MapSet.new()
    # Whether it gets all of them.
    full? = shared? == :full and opened.projects != %{}
    reach = if full?, do: {:opened, one}, else: one
    workers = views |> workers_json(reach, unseen) |> put_starters(views, key_focus)
    by_ref = Map.new(workers, &{&1["ref"], &1["domain"]})

    keep = fn json ->
      domain = domain_atom(json["domain"])
      seen? and DomainFocus.matches?(domain, focus) and one in [nil, domain]
    end

    listed = fn rows ->
      rows = if seen?, do: rows, else: []

      {rows, others} =
        if one,
          do: Enum.split_with(rows, &(Scope.row_domain(&1, lookup) == one)),
          else: {rows, []}

      own =
        rows
        |> Enum.map(&row_json(&1, one || DomainFocus.domain_of(&1, lookup)))
        |> unanswered(rows)
        |> unnamed_askers(rows, one)
        |> named_readers(rows, one)
        |> Enum.filter(keep)
        |> Enum.map(&ScribeNote.withhold(&1, key_focus))

      own ++ for(row <- Scope.opened_rows(others, opened), do: opened_row(row, other(one)))
    end

    pr_filter = effective_domain_filter(focus, key_focus)
    pr_keep = fn json -> matches_domain_filter?(domain_atom(json["domain"]), pr_filter) end
    # No page may be open here, so the reading machine keeps the catalog, and
    # with it the account of each login, from going stale.
    HostCatalog.ensure_fresh()
    host = HostCatalog.snapshot()
    domains = Ontic.Domains.snapshot(nil)
    # Whether the link manages this machine, by default one with both domains.
    may_update? = seen? and if(is_nil(manages?), do: one == nil, else: manages?)
    whole? = may_update? and Scope.sees_all?(if one, do: [one], else: [:work, :personal])

    on = Instances.enabled_harnesses()

    profiles =
      Map.new(host.profiles, fn {harness, names} ->
        {harness,
         for(
           name <- names,
           seen?,
           harness in on,
           not Ontic.Domains.disabled?(domains, {harness, name}),
           one in [nil, Ontic.Domains.mapped_domain(domains, {harness, name}) || :work],
           do: name
         )}
      end)

    agents = attention.agents |> calm(unseen) |> unnamed(one)
    shared = if one, do: agent_domains(agents, lookup, by_ref)
    theirs = opened_agents(opened, agents, by_ref)
    agents = agents_json(agents, lookup, by_ref, key_focus, shared, theirs, now)

    # A repository of one domain can stand under a project of the other.
    domains_of = if one, do: Map.new(Repo.all(from p in Project, select: {p.slug, p.domain}))

    pr_watches =
      for watch <- pr_watches_json(now, one),
          pr_keep.(watch),
          do:
            if(one in [nil, domains_of[watch["project"]]],
              do: watch,
              else: %{watch | "project" => nil}
            )

    flows = one |> flows_json() |> Enum.filter(pr_keep)
    outbox_summary = outbox_summary_json(pr_filter)
    workers = newest_first(Enum.filter(workers, keep) ++ opened_workers(opened, workers, full?))

    %{
      "instance" => Instances.name(),
      "instance_id" => Instances.local!().id,
      "machines" => machines_json(key_focus),
      "at" => now,
      "build" => build_json(),
      "protocol_version" => Ontic.Fleet.Protocol.version(),
      "waiting" => listed.(rows),
      "snoozed" => listed.(away),
      "answered" => listed.(answered),
      "silent" => silent_json(attention, key_focus),
      "agents" => for(a <- agents, a["shared"] == true or keep.(a), do: bare(a)),
      # A machine Ontic cannot place learns of none, whatever it asks for.
      "put_away" => PutAway.counts(effective_domain_filter(focus, key_focus)),
      "leads" => (key_focus |> leads_json() |> Enum.filter(keep)) ++ opened_leads(opened, full?),
      "workers" => Enum.map(workers, &bare/1),
      # The list can be cut, and a start must not go to a machine that only looks free.
      "active_workers_count" => Enum.count(workers, &(&1["state"] in Machines.busy())),
      "flows" => flows,
      "pr_watches" => Enum.map(pr_watches, &bare/1),
      "outbox_summary" => outbox_summary,
      "transcripts" => HostCatalog.Transcripts.to_json(host.transcripts, key_focus, domains),
      # The sizes cover both domains, so only a link for both gets them.
      "kept" => if(key_focus == :all, do: Ontic.Ops.Kept.to_json(Ontic.Ops.Kept.current())),
      "logins" => logins_json(key_focus, domains),
      # Only for a link that manages this machine (`Scope.manages?/1`).
      "mcpd" => if(may_update?, do: mcpd_json()),
      "truncated" => %{"workers" => 0, "agents" => 0, "pr_watches" => 0, "flows" => 0},
      "follower" => follower(),
      "updates" => updates(not whole?),
      "capabilities" => %{
        "schedules" => true,
        "memory" => true,
        # Whether the owner sees and approves its kinds of fact from the reading machine.
        "memory_kinds" => whole?,
        # Whether it lists its people and merges two things for the reading machine.
        "memory_things" => whole?,
        # Whether its setup pages open in a frame on the reading machine.
        "setup_pages" => whole?,
        # Whether it finds agents, tickets, facts and sessions for the reading machine.
        "search" => true,
        "experiments" => true,
        # Whether the owner tries a change on its agents from the reading machine.
        "eval_changes" => whole?,
        # Whether the owner sets up a sweep of them from there.
        "eval_sweeps" => whole?,
        "schedule_details" => true,
        "schedule_edits" => true,
        "pull_requests" => true,
        "sessions" => true,
        "subscriptions" => true,
        "event_logins" => true,
        "event_direct" => true,
        "usage" => true,
        "project_edit" => true,
        "project_autonomy" => true,
        "project_uploads" => true,
        "project_work" => true,
        "project_worktrees" => true,
        "project_facts" => true,
        "project_archived" => true,
        "project_archive" => true,
        "project_sources" => true,
        "project_accounts" => true,
        "project_timeline" => true,
        "project_truth" => true,
        "project_list" => true,
        "project_impact" => true,
        "project_fact" => true,
        "project_backfill" => true,
        "repos" => true,
        "telemetry" => true,
        "artifacts" => true,
        "harnesses" => Instances.enabled_harnesses(),
        "profiles" => profiles,
        "skills" =>
          if(seen? and scanned?(host, :skills_error), do: Enum.map(host.skills, & &1.name)),
        "mounts" => if(scanned?(host, :mounts_error), do: mount_names(host.mounts, key_focus)),
        "boards" => boards(key_focus),
        "mcpd_cards" => match?(:ok, Poller.status()),
        "worker_cap" => Workers.cap(),
        # The runs of an eval it takes at once from a linked machine.
        "eval_runs" => Ontic.Evals.Experiments.at_once(),
        "cli_sessions" => true,
        "backfill_sessions" => true,
        "backfill_harnesses" => Enum.map(Ontic.Archive.harnesses(), &Atom.to_string/1),
        "backfill_tail" => true,
        "home_actions" => true,
        # Clear stale there takes this machine's old reports, digests and notes too.
        "clear_stale" => true,
        # A flagged ticket here takes its label off and asks its agent what it needs.
        "flags" => true,
        "snooze" => true,
        "row_acts" => true,
        "worker_pins" => true,
        # A worker's card there can ask for the rest (ontic.workers.linked_card).
        "worker_card" => true,
        # And Peek there for what the worker does now.
        "worker_peek" => true,
        "thread_pictures" => true,
        # A card here takes the owner's own words as the answer, and a note after it.
        "own_words" => true,
        "approval_notes" => true,
        # An ask that hit a workspace limit takes Raise permanently.
        "raise_limit" => true,
        # The Operator here takes a failure of this machine from the page there.
        "diagnose" => true,
        # The owner can ask about a card that waits here (ontic.attention.card_asks).
        "card_asks" => true,
        # An answer there can change the text of a draft (ontic.attention.draft_asks).
        "draft_asks" => true,
        # Whether a chief of staff works here, so the owner can use it in place of the one there.
        "chief_here" => Ontic.Agents.Rest.here?(),
        # The Operator's slug, when an agent's message over this link gets to it.
        "operator" => if(seen?, do: Ontic.Messages.operator_for(one)),
        "thread_tree" => true,
        "start_ids" => true,
        "swarms" => true,
        "start_places" => true,
        "start_host" => true,
        "tickets" => true,
        "ticket_changes" => true,
        "ticket_dependencies" => true,
        "handover" => true,
        "handover_grade" => true,
        "handover_digest" => true,
        "start_branch" => true,
        "worker_sessions" => true,
        "start_effort" => true,
        "page_places" => true,
        "pr_watches" => true,
        # Watch PR there can ask for the repositories and who can wake here.
        "pr_watch_form" => true,
        "flows" => true,
        "owner_edits" => true,
        # A shared project's threads take the owner's files (ontic.access.req.shared_project).
        "shared_files" => true,
        # Whether the owner and agents there start threads in the projects opened to this link.
        "shared_starts" => full?,
        # Whether the owner there reads and changes the tickets of those projects.
        "shared_tickets" => full?,
        "fact_sync" => FactSync.on?(),
        # Whether the reading machine may approve and run them.
        "updates" => may_update?,
        # Whether it checks its programs and MCP servers for the reading machine.
        "machine_check" => may_update?,
        # Whether the owner sees and changes its settings from the reading machine.
        "settings" => may_update?,
        "measure_limits" => true
      }
    }
    |> Map.merge(load_json())
  end

  defp boards(:none), do: []
  defp boards(:all), do: Ontic.Bw.boards()
  defp boards(one), do: Ontic.Bw.boards({:domain, one})

  # The sources that this machine has not read for some time, so that Home there does not say
  # All clear. An older Ontic sends no `since` and names mcpd also where it never was.
  defp silent_json(_attention, :none), do: []

  defp silent_json(attention, key_focus) do
    for {source, _message} <- Attention.failing(attention),
        status = silent_status(source, attention, key_focus),
        status != :ok,
        do: %{
          "source" => source,
          "partial" => status == :partial,
          "since" => Attention.failing_since(attention, source)
        }
  end

  # A link for one domain hears of that domain's boards only.
  defp silent_status(:bw, _attention, one) when one != :all,
    do: Attention.Bw.status(Ontic.Bw.boards({:domain, one}))

  defp silent_status(source, attention, _key_focus),
    do: if(Attention.partial?(attention, source), do: :partial, else: :failing)

  # A row without what is empty, off or 0. Every reader takes a field that is not there as that.
  defp bare(row) do
    Map.reject(row, fn {field, value} ->
      value in [nil, false, 0, []] and field not in @always_said
    end)
  end

  @doc "The logins a link for `domains` may know, with their last limits (`Ontic.Logins.to_json/2`)."
  @spec logins_json([atom()] | nil) :: [map()]
  def logins_json(domains), do: logins_json(key_focus(domains), Ontic.Domains.snapshot(nil))

  defp logins_json(key_focus, domains),
    do: Ontic.Logins.to_json(domains, &login_visible?(&1, key_focus))

  @doc """
  What mcpd does here, `connected`, `off`, `unreachable` or `checking`, and when it last
  answered. Nil where Ontic has no mcpd. The words of an error stay here, since they can name an
  address.
  """
  @spec mcpd_json() :: map() | nil
  def mcpd_json do
    host = HostCatalog.snapshot()

    if Process.whereis(Poller) do
      state =
        case {host[:mcpd_off?], Poller.status()} do
          {true, _status} -> "off"
          {_on, :ok} -> "connected"
          {_on, {:failing, _message}} -> "unreachable"
          {_on, _starting} -> "checking"
        end

      %{"state" => state, "checked_at" => Poller.checked_at()}
    end
  end

  # Stricter than a row: a login with no domain goes only to a machine that
  # serves both, and a machine Ontic cannot place learns of none. The focus only
  # narrows what a page shows, and marks and numbers cross under any.
  defp login_visible?(domain, key_focus), do: key_focus in [:all, domain]

  # Which projects are here and who leads each, also when that conversation is settled and
  # so is no agent row. The reader's sidebar takes "projects" for its own list, hence the name.
  defp leads_json(key_focus) do
    projects =
      for p <- Projects.list(as: :owner), login_visible?(p.domain, key_focus), do: p

    repositories = Repository.all(projects)
    domains = if key_focus == :all, do: [:work, :personal], else: [key_focus]

    for project <- projects do
      lead = Lead.chat_for(project, domains)

      %{
        "slug" => project.slug,
        "name" => project.name,
        "domain" => project.domain,
        "rail_pinned" => project.rail_pinned,
        "lead" => lead && %{"slug" => lead.slug, "name" => lead.name},
        # Also when there is none, so that a reader knows this Ontic has pins.
        "lead_pin" => LeadPin.wire(project, domains)
      }
      |> Map.merge(repository_json(repositories[project.id]))
      |> Map.merge(opened_json(project))
    end
  end

  # Agents reach its lead from there also when the other side of the link lacks its domain.
  defp opened_json(project),
    do: if(Ontic.Autonomy.linked_messages?(project), do: %{"opened" => true}, else: %{})

  # An agent whose own project the link may not see can run a thread of one that it sees. With no
  # title that thread goes by the agent's name, so there it goes by its project's.
  defp unnamed(agents, one) do
    closed = Shared.unnamed(one, for(%{agent_id: "" <> _ = id} <- agents, do: id))
    ids = for %{thread_id: "" <> _ = id, agent_id: agent} <- agents, agent in closed, do: id
    untitled = Repo.all(from t in Thread, where: t.id in ^ids and is_nil(t.title), select: t.id)

    for agent <- agents,
        do:
          if(agent.thread_id in untitled,
            do: %{agent | name: agent.project || agent.name},
            else: agent
          )
  end

  defp unnamed_askers(jsons, rows, one) do
    asker = fn
      %{data: %{hold: hold}} -> hold && hold.agent_id
      %{data: %{schedule: schedule}} -> schedule.agent_id
      %{data: %{watch: watch}} -> watch.created_by_agent_id
      _row -> nil
    end

    closed = Shared.unnamed(one, for("" <> _ = id <- Enum.map(rows, asker), do: id))

    for {json, row} <- Enum.zip(jsons, rows),
        do: if(asker.(row) in closed, do: %{json | "who" => "Another agent"}, else: json)
  end

  # Whom a command's message was for. It stands beside the detail, whose digest is the same for
  # every link, and an agent of the other domain stays unnamed.
  defp named_readers(jsons, rows, one) do
    closed = Shared.unnamed(one, for(%{data: %{reader_id: "" <> _ = id}} <- rows, do: id))

    for {json, row} <- Enum.zip(jsons, rows) do
      case row do
        %{data: %{reader: "" <> _ = name, reader_id: id}} ->
          if id in closed, do: json, else: Map.put(json, "reader", name)

        _none ->
          json
      end
    end
  end

  # How many agents work here counts those of the other domain too, and so do the updater's
  # own words while it waits for them. Only a link that sees all of this machine gets them.
  @doc "What a linked machine reads of the updates here, over a link for `domains`."
  @spec updates_json([Scope.domain()]) :: map() | nil
  def updates_json(domains), do: updates(not Scope.sees_all?(domains))

  defp updates(uncounted?) do
    status = Ontic.Updates.Machine.status()

    cond do
      status == nil ->
        nil

      uncounted? ->
        last = status.last && %{status.last | agents: nil}

        everywhere(%{status | agents: nil, last: last, waiting: uncounted(status.waiting)})

      true ->
        everywhere(status)
    end
  end

  defp everywhere(status), do: Map.put(status, :everywhere, Ontic.Updates.Everywhere.here())

  defp uncounted(%{why: :quiet} = waiting), do: %{waiting | text: nil}
  defp uncounted(waiting), do: waiting

  defp other(:work), do: :personal
  defp other(:personal), do: :work
  defp other(nil), do: nil

  ## What the owner opened to a link with one domain

  # Its lead is named also when it has no row, as one that is settled. `whole` tells the other
  # machine that it gets all of the project.
  defp opened_leads(opened, whole?) do
    for {_id, project} <- opened.projects, project.archived_at == nil do
      lead = Shared.lead(opened, project)

      %{
        "slug" => project.slug,
        "name" => project.name,
        "domain" => project.domain,
        "shared" => true,
        "rail_pinned" => project.rail_pinned,
        "lead" => lead && %{"slug" => lead.slug, "name" => lead.name}
      }
      |> Map.merge(if(whole?, do: %{"whole" => true}, else: %{}))
    end
  end

  # A helper's question stands in the thread that asked for the helper, whose own page stays here.
  defp opened_row(row, domain) do
    thread =
      case row.data[:asked_in] do
        %{path: "/chat/" <> slug} -> slug
        _none -> row_thread(row)
      end

    row
    |> row_json(domain, &OperatorController.opened_detail/1)
    |> Map.merge(%{
      "shared" => true,
      "thread" => thread,
      # As `OnticWeb.Peer.Scope` answers for a card of a project that was only opened.
      "asks_off" => "This machine answers questions about this card on its own page alone."
    })
  end

  # The agents as they stand without what waits for the owner here, for those in `unseen`.
  defp calm(agents, unseen) do
    ids = for %{key: key, session_id: "" <> _ = id} <- agents, key in unseen, do: id
    sessions = Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})

    for agent <- agents do
      agent = if agent.key in unseen, do: calm_helpers(agent), else: agent

      if agent.key in unseen and agent.presence == :waiting do
        presence = sessions[agent.session_id] |> unasked() |> Presence.of()
        %{agent | presence: presence} |> Map.put(:own_presence, presence)
      else
        agent
      end
    end
  end

  defp calm_helpers(agent) do
    working = &if(&1.presence == :waiting, do: %{&1 | presence: :working}, else: &1)
    Map.update(agent, :helpers, [], fn helpers -> Enum.map(helpers, working) end)
  end

  defp unasked(%Session{status: :waiting} = session), do: %{session | status: :running}
  defp unasked(session), do: session

  # A worker with what a row shows and no button: not what it does now, nor why it stopped. A link
  # that gets all of the project has the whole row and the buttons.
  defp opened_workers(opened, workers, whole?) do
    open = Shared.open(opened, :worker, Enum.map(workers, & &1["ref"]))

    for %{"ref" => ref} = json <- workers, ref in open do
      if whole?,
        do: Map.merge(json, %{"shared" => true, "whole" => true}),
        else:
          json
          |> Map.take(~w(key domain ref ticket_id title state project harness mark at))
          |> Map.put("shared", true)
    end
  end

  # The project of each agent row that is opened, by the row's key.
  defp opened_agents(%{projects: none}, _agents, _by_ref) when none == %{}, do: %{}

  defp opened_agents(opened, agents, by_ref) do
    {threads, others} = Enum.split_with(agents, &(&1.thread_id != nil))
    {workers, chats} = Enum.split_with(others, &Map.has_key?(by_ref, &1.slug))

    for {kind, rows, id} <- [
          {:thread, threads, & &1.thread_id},
          {:worker, workers, & &1.slug},
          {:agent, chats, & &1.agent_id}
        ],
        ids = for(row <- rows, "" <> _ = one <- [id.(row)], do: one),
        open = Shared.open(opened, kind, ids),
        projects = projects_of(kind, open),
        row <- rows,
        id.(row) in open,
        into: %{},
        do: {row.key, opened.projects[projects[id.(row)]]}
  end

  defp projects_of(kind, ids) do
    ids = MapSet.to_list(ids)

    case kind do
      :thread ->
        from t in Thread, where: t.id in ^ids, select: {t.id, t.project_id}

      :worker ->
        from w in Worker, where: w.ticket_ref in ^ids, select: {w.ticket_ref, w.project_id}

      :agent ->
        from a in Agent, where: a.id in ^ids, select: {a.id, a.project_id}
    end
    |> Repo.all()
    |> Map.new()
  end

  # It names no parent and no starter that is not opened too, and no count.
  defp opened_agent(json, agent, info, project, seen) do
    theirs? = Tree.theirs?(info)

    json
    |> Map.take(
      ~w(key domain slug name presence harness last_active_at mark open pinned pinned_at created_at lead)
    )
    |> Map.merge(%{
      "domain" => project.domain,
      "shared" => true,
      "project_slug" => project.slug,
      "project_name" => project.name,
      "parent_thread_slug" => seen[info.parent],
      "started_by" => info.thread.started_by,
      "owner_last_wrote_at" => info.thread.owner_last_wrote_at,
      "unread_reply" => agent.unread? and theirs?,
      "no_answer" => agent.unread? and theirs? and agent.no_answer?,
      "failed" => agent.unread? and theirs? and agent.failed?,
      "finished_at" => if(theirs?, do: agent[:finished_at])
    })
    |> Map.reject(fn {_field, value} -> value in [nil, false] end)
    # Left out, it would read as a lead from an older Ontic.
    |> Map.put("lead", json["lead"] == true)
  end

  # Neither field when another project here stands for the same repository.
  defp repository_json({:ok, key}), do: %{"repo" => key}
  defp repository_json(:none), do: %{"no_repo" => true}
  defp repository_json(:unknown), do: %{}

  defp scanned?(host, error_key), do: host.checked_at != nil and Map.get(host, error_key) == nil

  defp mount_names(_mounts, :none), do: nil
  defp mount_names(mounts, :all), do: Enum.map(mounts, & &1.name)

  defp mount_names(mounts, domain) do
    domains = Ontic.Domains.snapshot(nil)
    for mount <- mounts, HostCatalog.Mcp.serves?(mount.profiles, domain, domains), do: mount.name
  end

  @doc """
  Fits `snapshot` under `max` bytes of JSON. Waiting items always stay.
  The steps of flows go first, then the ended pull request watches, the finished
  workers, the other workers, the other watches, flows and agents, in each part
  the oldest first and each counted under `truncated`. If that is not enough,
  the largest details go, of snoozed items first, then of answered and waiting ones,
  and those items are decided here.

  The whole snapshot is encoded once and each row at most twice, so the time
  grows with its size and not with the number of rows it cuts.
  """
  @spec fit(map(), pos_integer()) :: map()
  def fit(snapshot, max), do: snapshot |> split(max) |> elem(0)

  @doc """
  The same with what was cut, by list, for `Ontic.Fleet.SnapshotRest.pages/1`. It takes a snapshot
  that some rows were left out of already together with those rows.
  """
  @spec split(map() | {map(), left()}, pos_integer()) :: {map(), left()}
  def split({snapshot, left}, max) do
    {finished, active} = Enum.split_with(snapshot["workers"], &finished?/1)
    snapshot = Map.put(snapshot, "workers", active ++ finished)
    size = json_size(snapshot) + if(left == %{}, do: 0, else: SnapshotRest.names_max())

    if size <= max,
      do: {snapshot, left},
      else: cut(snapshot, left, size + @count_room + SnapshotRest.names_bytes(size - max) - max)
  end

  def split(snapshot, max), do: split({snapshot, %{}}, max)

  # The workers and watches that ended before the last day, or before the last 20 that ended. They
  # hardly change, so in pages they cross once and not with each read. An older Ontic does not ask
  # for that and gets them in the snapshot.
  defp older_apart(snapshot, false), do: {snapshot, %{}}

  defp older_apart(snapshot, true) do
    Enum.reduce(
      [{"workers", &finished?/1, & &1["at"]}, {"pr_watches", &ended_watch?/1, &watch_at/1}],
      {snapshot, %{}},
      fn {list, ended?, at}, {snapshot, left} ->
        case older(snapshot[list], ended?, at, snapshot["at"]) do
          [] ->
            {snapshot, left}

          older ->
            snapshot =
              snapshot
              |> Map.update!(list, &(&1 -- older))
              |> put_in(["truncated", list], length(older))

            {snapshot, Map.put(left, list, older)}
        end
      end
    )
  end

  # The oldest first, as pages want them.
  defp older(rows, ended?, at, now) do
    since = DateTime.add(now, -@recent_seconds)

    {newest, rest} =
      rows |> Enum.filter(ended?) |> Enum.sort_by(at, {:desc, DateTime}) |> Enum.split(@recent)

    Enum.reverse(Enum.drop_while(newest, &DateTime.after?(at.(&1), since)) ++ rest)
  end

  defp watch_at(watch),
    do: watch["state_changed_at"] || watch["updated_at"] || watch["inserted_at"]

  # `over` is how many bytes still have to go.
  defp cut(snapshot, left, over) do
    {{snapshot, left}, _over} =
      {{snapshot, left}, over}
      |> bare_flows()
      |> cut_rows("pr_watches", &oldest_watches(&1, fn watch -> ended_watch?(watch) end))
      |> cut_rows("workers", &last_first(&1, fn worker -> finished?(worker) end))
      |> cut_rows("workers", &last_first/1)
      |> cut_rows("pr_watches", &oldest_watches/1)
      |> cut_rows("flows", &last_first/1)
      |> cut_rows("agents", &last_first/1)
      |> drop_details("snoozed")
      |> drop_details("answered")
      |> drop_details("waiting")

    {snapshot, left}
  end

  defp finished?(worker), do: worker["state"] in @finished
  defp ended_watch?(watch), do: watch["status"] in @ended_watches

  # The steps of a flow go before any row does. Its card then shows the counts.
  defp bare_flows({{%{"flows" => [_ | _] = flows} = snapshot, left}, over}) do
    bare = Enum.map(flows, &Map.delete(&1, "steps"))
    steps = for %{"steps" => _} = flow <- flows, do: Map.take(flow, ~w(id steps))

    {{%{snapshot | "flows" => bare}, Map.put(left, "steps", steps)},
     over - (json_size(flows) - json_size(bare))}
  end

  defp bare_flows(fit), do: fit

  # `order` takes the rows with their positions and answers those that may go,
  # the first to go first. The rows that stay keep their order.
  defp cut_rows({{snapshot, left}, over}, field, order) when over > 0 do
    rows = Enum.with_index(snapshot[field] || [])
    ordered = order.(rows)
    # Each row takes a comma with it.
    {gone, over} = take_until_fits(ordered, over, &(json_size(&1) + 1))

    if gone == %{} do
      {{snapshot, left}, over}
    else
      kept = for {row, at} <- rows, not is_map_key(gone, at), do: row
      cut = for {row, at} <- ordered, is_map_key(gone, at), do: row

      snapshot =
        snapshot
        |> Map.put(field, kept)
        |> update_in(["truncated", Access.key(field, 0)], &(&1 + map_size(gone)))

      {{snapshot, Map.update(left, field, cut, &(&1 ++ cut))}, over}
    end
  end

  defp cut_rows(fit, _field, _order), do: fit

  # Workers, flows and agents come newest first, so the last one goes first.
  defp last_first(rows, part \\ fn _row -> true end),
    do: rows |> Enum.filter(fn {row, _at} -> part.(row) end) |> Enum.reverse()

  # Watches come by repository and number, so their times say which is oldest.
  defp oldest_watches(rows, part \\ fn _row -> true end) do
    rows
    |> Enum.filter(fn {watch, _at} -> part.(watch) end)
    |> Enum.sort_by(fn {watch, _at} -> to_string(watch_at(watch)) end)
  end

  defp drop_details({{snapshot, left}, over}, field)
       when over > 0 and is_map_key(snapshot, field) do
    items = Enum.with_index(snapshot[field])

    {bare, over} =
      items
      |> Enum.filter(&match?({%{"detail" => %{}}, _at}, &1))
      |> Enum.sort_by(fn {item, _at} -> json_size(item["detail"]) end, :desc)
      |> take_until_fits(over, &(json_size(&1) - json_size(without_detail(&1))))

    cut = for {item, at} <- items, is_map_key(bare, at), do: Map.take(item, ~w(id detail digest))

    items =
      for {item, at} <- items, do: if(is_map_key(bare, at), do: without_detail(item), else: item)

    {{%{snapshot | field => items}, Map.put(left, field, cut)}, over}
  end

  defp drop_details(fit, _field), do: fit

  defp without_detail(item), do: %{item | "detail" => nil, "digest" => nil}

  # Takes rows in this order until nothing is over, and answers their positions.
  defp take_until_fits(rows, over, saves) do
    Enum.reduce_while(rows, {%{}, over}, fn
      {row, at}, {taken, over} when over > 0 ->
        {:cont, {Map.put(taken, at, true), over - saves.(row)}}

      _row, done ->
        {:halt, done}
    end)
  end

  defp json_size(term), do: term |> Jason.encode_to_iodata!() |> IO.iodata_length()

  # FC2b merges peers' rows into the attention state; a snapshot carries
  # only what started here. A login that fails stands on the Home of each machine that listens
  # to it, so it goes to no other (ontic.events.failing_login).
  defp local?(%{kind: :failed_login}), do: false
  defp local?(row), do: Map.get(row.data, :instance) in [nil]

  defp domain_atom(domain) when domain in [:work, :personal], do: domain
  defp domain_atom("work"), do: :work
  defp domain_atom("personal"), do: :personal
  defp domain_atom(_none), do: nil

  # What runs or waits first, then the off threads by when each was last
  # active, the newest 200, so a full snapshot cuts the oldest. An off one with live work
  # under it counts as live.
  defp off_last(agents) do
    {off, live} =
      Enum.split_with(agents, &(&1.thread_id != nil and &1.presence == :off and not &1.needed?))

    live ++
      (off
       |> Enum.sort_by(&(&1.last_active_at || &1.created_at), {:desc, DateTime})
       |> Enum.take(@off_threads))
  end

  # What a link with one domain does not get takes no place from what it gets, and the threads
  # of an opened project have places of their own.
  defp off_last(agents, nil, _key_focus, _theirs), do: off_last(agents)

  defp off_last(agents, shared, key_focus, theirs) do
    {opened, agents} = Enum.split_with(agents, &is_map_key(theirs, &1.key))
    off_last(for(a <- agents, shared[a.key] == key_focus, do: a)) ++ off_last(opened)
  end

  @doc """
  `holds`, waiting or settled, by their id, as the snapshot gives a link for `one` domain, or for
  both with nil, what waits here. A settled one says how it ended too. One that the link may not
  see is left out. In an opened thread (`Scope.reach/1`) go those of the opened project too.
  """
  @spec holds_json([Hold.t()], Scope.reach()) :: %{String.t() => map()}
  def holds_json([], _reach), do: %{}
  def holds_json(holds, {:opened, one}), do: holds_json(holds, one, Shared.with_link(one))
  def holds_json(holds, one), do: holds_json(holds, one, nil)

  defp holds_json(holds, one, shared) do
    rows = Attention.rows_of(holds)
    lookup = DomainFocus.lookup(sessions: DomainFocus.row_sessions(rows))

    {rows, others} =
      if one, do: Enum.split_with(rows, &(Scope.row_domain(&1, lookup) == one)), else: {rows, []}

    opened = if shared, do: Scope.opened_rows(others, shared), else: []

    rows
    |> Enum.map(&row_json(&1, one || DomainFocus.domain_of(&1, lookup)))
    |> unanswered(rows)
    |> unnamed_askers(rows, one)
    |> Enum.zip(rows)
    |> Enum.concat(for(row <- opened, do: {opened_row(row, other(one)), row}))
    |> Map.new(fn {json, %{data: %{hold: hold}}} ->
      {hold.id, Map.merge(json, settled(hold, one))}
    end)
  end

  defp settled(%Hold{status: :pending}, _one), do: %{}

  defp settled(%Hold{} = hold, one) do
    # What went wrong can name a path of this machine.
    names? = one != nil and hold.status == :failed
    words = &if(names? and is_binary(&1), do: Ontic.Paths.names_only(&1), else: &1)

    %{
      "settled" => %{
        "status" => hold.status,
        "result" => words.(hold.result),
        "at" => hold.updated_at,
        "used_at" => hold.used_at,
        "said" => said(hold.payload || %{}, words)
      }
    }
  end

  # What the owner answered, without what this machine made of it. A decision's result holds the
  # choice and the note too, so `words` cuts all three alike.
  defp said(payload, words) do
    said = Map.take(payload, ~w(answers edited))

    case payload do
      %{"decision" => %{} = decision} ->
        decision =
          decision |> Map.take(~w(choice note own)) |> Map.new(fn {k, v} -> {k, words.(v)} end)

        Map.put(said, "decision", decision)

      _none ->
        said
    end
  end

  # Each waiting item carries what its object shows and the digest of it,
  # which a decision sent back must match (ontic.attention.remote_approvals).
  defp row_json(row, domain, detail \\ &OperatorController.detail/1) do
    detail = detail.(row)

    %{
      "domain" => domain,
      "id" => row.id,
      "group" => row.group,
      "holds_up" => row.shelf == :agents,
      "kind" => row.kind,
      "source" => row.source,
      "title" => row.title,
      "action" => row.action,
      "at" => row.at,
      "who" => row.who[:name],
      "session_id" => row_session(row),
      "thread" => row_thread(row),
      "snoozed_until" => snoozed_until(row),
      "answer" => answer(row),
      "answer_at" => answer_at(row),
      "resting" => match?(%{hold: %{resting: true}}, row.data),
      "mark" => pick_json(row.who[:pick]),
      "detail" => detail,
      "digest" => detail && Remote.digest(detail)
    }
  end

  # Why nobody here may answer a question about a card, so a page there does not offer one
  # (ontic.attention.card_ask_domain).
  defp unanswered(items, rows) do
    why = rows |> Enum.filter(&takes_questions?/1) |> Place.nobody()

    for item <- items do
      case why[item["id"]] do
        nil -> item
        {words, nil} -> Map.put(item, "asks_off", words)
        {words, domain} -> Map.merge(item, %{"asks_off" => words, "asks_domain" => domain})
      end
    end
  end

  defp takes_questions?(%{data: %{hold: %Hold{status: status}}}) when status != :pending,
    do: false

  defp takes_questions?(row), do: row.kind in Asks.kinds()

  defp snoozed_until(%{data: %{hold: %{snoozed_until: until}}}), do: until
  defp snoozed_until(_row), do: nil

  # The choice and the note, or the note alone of an answer that was taken back.
  defp answer(%{data: %{hold: %{answer: %{} = answer}}}),
    do: Map.take(answer, ~w(choice note own acts why))

  defp answer(_row), do: nil

  defp answer_at(%{data: %{hold: %{answer_at: at}}}), do: at
  defp answer_at(_row), do: nil

  # The session a hold or an item came from, so the other machine stands
  # it in that session's thread whatever the thread is named.
  defp row_session(%{data: %{hold: %{session_id: id}}}), do: id
  defp row_session(%{data: %{item: %{refs: %{"session_id" => id}}}}), do: id
  defp row_session(_row), do: nil

  # The slug of the thread a hold came from. A decision outlives the session that
  # asked for it, so the session alone does not find its thread.
  defp row_thread(%{data: %{hold: %{}, path: "/chat/" <> slug}}), do: slug

  # An ask to move a thread is answered there.
  defp row_thread(%{data: %{item: %{kind: :thread_move, refs: %{"thread_id" => id}}}}), do: id
  defp row_thread(_row), do: nil

  # Each row with what `Ontic.Threads.Tree` says of it. The counts come from every row
  # and every archived child, so they hold when the list is cut.
  defp agents_json(agents, lookup, by_ref, key_focus, shared, theirs, now) do
    tree = Tree.read(agents, now)
    guards = guards(agents, key_focus)

    listed =
      for agent <- agents |> parents_first(tree) |> off_last(shared, key_focus, theirs),
          do: {agent, agent_json(agent, lookup, by_ref, key_focus, shared)}

    seen = Map.new(listed, fn {agent, json} -> {agent.key, {json["slug"], json["domain"]}} end)

    opened =
      for {%{key: key}, json} <- listed,
          is_map_key(theirs, key),
          into: %{},
          do: {key, json["slug"]}

    for {agent, json} <- listed do
      info = tree[agent.key]

      if project = theirs[agent.key],
        do: opened_agent(json, agent, info, project, opened),
        else:
          json
          |> Map.merge(tree_json(agent, info, seen, key_focus))
          |> Map.merge(guard_json(guards[agent.key]))
    end
  end

  # How many watches and routines guard each row, for its clock there. A link with one domain
  # hears only of those of its domain.
  defp guards(agents, key_focus) do
    guarded = for %{guard_count: count, key: key} <- agents, count > 0, do: {key, count}

    if key_focus == :all,
      do: Map.new(guarded),
      else: guarded |> Enum.map(&elem(&1, 0)) |> ThreadGuard.counts_of(key_focus)
  end

  defp guard_json(nil), do: %{}
  defp guard_json(count), do: %{"guard_count" => count}

  # Where each agent row belongs for a link with one domain: by the thread's own project, the
  # agent's, and only without one by the login, which `lookup` leaves open for an agent on work.
  defp agent_domains(agents, lookup, by_ref) do
    thread_ids = for %{thread_id: id} when id != nil <- agents, do: id

    threads =
      Repo.all(
        from t in Thread,
          left_join: p in Project,
          on: p.id == t.project_id,
          where: t.id in ^thread_ids,
          select: {t, p.domain}
      )
      |> Map.new(fn {thread, domain} ->
        login = lookup.profiles[{thread.harness, thread.profile}]
        {thread.id, domain || Ontic.Threads.domain(thread, nil, login)}
      end)

    Map.new(agents, fn agent ->
      domain =
        cond do
          agent.thread_id != nil -> threads[agent.thread_id]
          Map.has_key?(by_ref, agent.slug) -> domain_atom(by_ref[agent.slug])
          domain = DomainFocus.domain_of(agent, lookup) -> domain
          true -> agent.agent_id |> Ontic.Agents.get() |> Scope.agent_domain()
        end

      {agent.key, domain}
    end)
  end

  # An off row that something live stands under, or that is pinned, is cut no sooner than the
  # live rows.
  defp parents_first(agents, tree) do
    above = fn key -> Stream.iterate(tree[key].parent, &(&1 && tree[&1].parent)) end

    needed =
      for agent <- agents,
          agent.presence != :off,
          key <- agent.key |> above.() |> Enum.take_while(& &1),
          into: MapSet.new(),
          do: key

    Enum.map(agents, &Map.put(&1, :needed?, &1[:pinned?] == true or &1.key in needed))
  end

  # A machine learns of no thread in a domain its key does not serve: not its slug, not the
  # name of who started the thread, and not a count. What is empty or 0 stays out, since the
  # snapshot has a size cap and `thread_tree` says this machine knows them.
  defp tree_json(agent, info, seen, key_focus) do
    {parent_slug, parent_domain} = parent_json(info, seen)
    parent? = parent_slug != nil and login_visible?(parent_domain, key_focus)
    counts = Tree.counts(info, &login_visible?(&1, key_focus))
    thread = info.thread

    %{
      "started_by" => thread.started_by,
      "starter_name" =>
        if(key_focus == :all or (parent? and started_from?(thread, info.parent)),
          do: thread.starter_name
        ),
      "parent_thread_slug" => if(parent?, do: parent_slug),
      # It began this one, so the name does not have to tell.
      "parent_started" => parent? and started_from?(thread, info.parent),
      "opener" => if(key_focus == :all, do: thread.opener),
      "moved_to" => Tree.moved_to(thread.away),
      "owner_last_wrote_at" => thread.owner_last_wrote_at,
      "unread_reply" => agent.unread? and Tree.theirs?(info),
      "no_answer" => agent.unread? and Tree.theirs?(info) and agent.no_answer?,
      "failed" => agent.unread? and Tree.theirs?(info) and agent.failed?,
      # When its last turn ended, only where Mark unread there would show.
      "finished_at" => if(Tree.theirs?(info), do: agent[:finished_at]),
      # An older Ontic draws this number. A newer one counts the helpers and threads it is sent.
      "active_descendants" => counts.active,
      "helpers" => helpers_json(agent, key_focus),
      "completed_24h" => Enum.sum(counts.day),
      # The same in eight parts of three hours, the oldest first.
      "completed_3h" => if(Enum.sum(counts.day) > 0, do: counts.day),
      "completed_7d" => counts.week
    }
    |> Map.reject(fn {_field, value} -> value in [nil, false, 0, []] end)
  end

  # Those that work or wait, by what they run and their title, never their brief or login.
  defp helpers_json(agent, key_focus) do
    for %{presence: presence} = helper <- agent[:helpers] || [],
        presence in [:working, :waiting],
        login_visible?(helper.domain, key_focus) do
      %{
        "id" => helper.id,
        "title" => helper.title,
        "label" => helper.label,
        "harness" => helper.harness,
        "runs" => helper.runs,
        "presence" => presence,
        "council" =>
          with(%{id: id, topic: topic} <- helper.council, do: %{"id" => id, "topic" => topic})
      }
    end
  end

  # Under the project's lead it can stand for want of its own, which may be one to hide.
  defp started_from?(%{starter: key}, parent), do: key == parent
  defp started_from?(thread, {:thread, id}), do: thread.parent_id == id
  defp started_from?(thread, {:chat, id}), do: thread.opener == "chat:" <> id
  defp started_from?(thread, {:worker, ref}), do: thread.opener == "worker:" <> ref

  defp parent_json(%{parent: nil}, _seen), do: {nil, nil}

  defp parent_json(%{parent: key, parent_domain: domain}, seen) do
    case {seen, key} do
      {%{^key => shown}, _key} -> shown
      {_seen, {kind, slug}} when kind in [:thread, :worker] -> {slug, domain}
      _chat -> {nil, nil}
    end
  end

  # An agent's stable key and its domain: a worker's agent takes its
  # worker's, the others their lookup's.
  # `open` says the other machine lists it too: an open thread, a chat that was
  # used or a worker. The threads put away here are not among the rows.
  # `repo` is the repository of its project, by which the other machine finds the
  # same project, and `no_repo` says that it has none, so its slug may match. Both go only to
  # a key that serves the row's domain.
  defp agent_json(agent, lookup, workers, key_focus, shared) do
    {key, domain} =
      cond do
        agent.thread_id != nil ->
          {"thread:" <> agent.slug, DomainFocus.domain_of(agent, lookup)}

        Map.has_key?(workers, agent.slug) ->
          {"worker:" <> agent.slug, workers[agent.slug]}

        true ->
          {"chat:" <> (agent.agent_id || agent.slug), DomainFocus.domain_of(agent, lookup)}
      end

    domain = if shared, do: shared[agent.key], else: domain
    served? = login_visible?(domain, key_focus)

    %{
      "key" => key,
      "domain" => domain,
      "slug" => agent.slug,
      "name" => agent.name,
      "presence" => agent.presence,
      # Only when it differs: working for what it waits on, and doing nothing itself.
      "own_presence" => if(agent[:own_presence] != agent.presence, do: agent[:own_presence]),
      "harness" => agent.harness,
      # Its model and effort in words, as a row of its own machine says them.
      "runs" =>
        with(
          %{model: model, effort: effort} <- agent[:session],
          do: Models.with_effort(model, effort)
        ),
      "last_active_at" => agent.last_active_at,
      # Why it is stuck, so a reader can group and dismiss it. Older releases read past it.
      "end_reason" => if(agent.presence == :stuck, do: agent[:end_reason]),
      "session_id" => agent.session_id,
      "mark" => pick_json(agent.mark),
      "open" => agent.open?,
      "pinned" => agent.pinned?,
      "pinned_at" => agent[:pinned_at],
      "created_at" => agent.created_at,
      "lead" => agent[:lead?] == true,
      "repo" =>
        if(served? and match?({:ok, _key}, agent.repository), do: elem(agent.repository, 1)),
      "no_repo" => served? and agent.repository == :none,
      "project_slug" => agent.project_slug,
      "project_name" => agent.project,
      # The project of any row, also of an agent or a worker that leads none.
      "of_project" => if(served?, do: with({_domain, slug} <- agent[:of_project], do: slug))
    }
  end

  # An agent's or a worker's stored pick, so a peer draws the same mark.
  defp pick_json(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  defp pick_json(_tile), do: nil

  defp workers_json(views, reach, unseen \\ nil) do
    one = with({:opened, only} <- reach, do: only)
    boards = opened_boards(reach)
    unseen = unseen || if(one, do: Scope.unseen(one), else: MapSet.new())

    views =
      for view <- views do
        if view.state == :waiting and {:worker, view.id} in unseen,
          do: %{view | state: unasked(view.session).status},
          else: view
      end

    ids = for %{worker: %{ticket_key_id: id}} <- views, not is_nil(id), do: id
    keys = Ontic.Bw.TicketKey.peer_keys(ids)
    ended = for %{session: %{id: id}, state: s} <- views, to_string(s) in @finished, do: id
    crashes = Workers.crashes(ended)
    working = Workers.still_working(for %{state: :idle, worker: worker} <- views, do: worker)
    plans = OnticWeb.WorkerCards.last_plans(views)
    starters = for %{worker: %{started_by_agent_id: "" <> _ = id}} <- views, do: id
    closed = Shared.unnamed(one, starters)
    diffs = with_diff(views, reach)
    marks = marks(views)

    for view <- views do
      view
      |> worker_json(keys, crashes, working)
      |> Map.merge(card_json(view, one, closed, marks, boards))
      |> then(&if(view.id in diffs, do: Map.put(&1, "diff", true), else: &1))
      |> put_plan(view.session && plans[view.session.id])
      |> unnamed(view.session || view.worker, one, marks)
    end
  end

  # The domain of each login the workers run on, looked up once for all its workers.
  defp marks(views) do
    logins =
      for view <- views,
          %{harness: harness, profile: profile} <- [
            WorkerComponents.worker_runs(view),
            view.session || view.worker
          ],
          harness && profile,
          uniq: true,
          do: {harness, profile}

    Map.new(logins, &{&1, Ontic.Domains.domain_of(&1)})
  end

  # The workers whose Diff the link may open, as their thread's page says it: their worktree is
  # still there. A repository is looked up once for all its workers.
  defp with_diff(views, reach) do
    roots =
      for %{session: %{}, worker: %{worktree: "" <> root, worktree_removed_at: nil}} = view <-
            views,
          do: {view.id, root}

    repos = Enum.group_by(roots, fn {_id, root} -> reach && Worktrees.common_dir(root) end)

    for {_repo, [{_id, root} | _] = workers} <- repos,
        Scope.folder?(reach, root),
        {id, _root} <- workers,
        into: MapSet.new(),
        do: id
  end

  # The boards that the link gets with the projects opened to it, by their path.
  defp opened_boards({:opened, only}), do: Shared.board_paths(only)
  defp opened_boards(_reach), do: []

  # What the card of a worker says under its title, and its ticket. A login, a starter and a
  # board of the other domain stay out, but for the `boards` of opened projects.
  defp card_json(%{worker: worker} = view, one, closed, marks, boards) do
    runs = WorkerComponents.worker_runs(view)
    login = {runs.harness, runs.profile}

    where =
      if runs.harness && runs.profile && shown?(one, login, marks),
        do: %{
          "profile" => runs.profile,
          "account" => Ontic.Logins.name(login),
          "domain" => marks[login]
        },
        else: %{}

    board = worker.board && Ontic.Bw.Store.board(worker.board)

    %{
      "runs_on" =>
        Map.merge(where, %{
          "harness" => runs.harness,
          "model" => runs.model,
          "effort" => runs[:effort]
        }),
      "started" => %{
        "by" => if(worker.started_by_agent_id not in closed, do: view.starter),
        "at" => WorkerComponents.started_at(view),
        "position" => view.position
      },
      "pr" => worker.pr_number,
      "board" =>
        if(board && (one in [nil, board[:domain]] or board.path in boards), do: board.slug)
    }
  end

  # How far an idle worker's last turn got, in words. The steps stay here, in its thread.
  defp put_plan(%{"state" => "idle"} = json, %{steps: steps}),
    do: Map.put(json, "plan", OnticWeb.Components.ThreadTrustComponents.plan_end(steps))

  defp put_plan(json, _none), do: json

  # Who started a worker from a linked machine, so a third machine can put its row under that
  # conversation (`Ontic.Fleet.Starters.among/1`). The key the start came with says which
  # domain its starter may be known in, and only a link that serves that one hears of it.
  defp put_starters(workers, views, key_focus) do
    Enum.zip_with(workers, views, fn json, %{worker: %{started_by_remote: by}} ->
      if by && starter_visible?(by, key_focus) do
        Map.put(json, "started_by_remote", %{
          "machine" => by["peer"],
          "conversation" => by["conversation"],
          "session" => by["session_id"]
        })
      else
        json
      end
    end)
  end

  # What came without a conversation can be from a starter of the other domain, or an older Ontic.
  defp starter_visible?(%{"conversation" => _, "domain" => domain}, key_focus),
    do: login_visible?(domain_atom(domain), key_focus)

  defp starter_visible?(_by, key_focus), do: key_focus == :all

  defp worker_json(view, keys, crashes, working) do
    worker = view.worker
    session_id = view.session && view.session.id

    %{
      "key" => "worker:" <> view.id,
      "domain" => (view.project && view.project.domain) || worker.domain,
      "ref" => view.id,
      "ticket_id" => worker.ticket_id || view.id,
      "board_key" => keys[worker.ticket_key_id],
      "title" => worker.title,
      "state" => worker_state(view, working),
      "stage" => worker.stage && to_string(worker.stage),
      "last_action" => last_action(view.last),
      "project" => view.project && view.project.slug,
      "session_id" => session_id,
      "turn" => view[:last_turn],
      "harness" => view.session && view.session.harness,
      "mark" => pick_json(Ontic.Agents.Icon.mark_for(worker)),
      "at" => worker.stopped_at || worker.merged_at || worker.started_at || worker.inserted_at
    }
    |> then(&if(worker.start_ids == [], do: &1, else: Map.put(&1, "start_ids", worker.start_ids)))
    |> then(&if(view.stopped_answering?, do: Map.put(&1, "stopped_answering", true), else: &1))
    |> then(&if(view.no_answer?, do: Map.put(&1, "no_answer", true), else: &1))
    |> then(&if(view.changed_protected?, do: Map.put(&1, "changed_protected", true), else: &1))
    |> then(
      &if(is_map_key(crashes, session_id),
        do: Map.merge(&1, %{"crashed" => true, "last_error" => crashes[session_id]}),
        else: &1
      )
    )
    |> Map.merge(broke(view))
  end

  # What a program wrote as it crashed can name its login, and so can a failed start.
  defp unnamed(json, %{harness: harness, profile: profile}, one, marks)
       when is_map_key(json, "last_error") or is_map_key(json, "start_error") do
    if shown?(one, {harness, profile}, marks),
      do: json,
      else:
        json |> Map.delete("last_error") |> Map.replace("start_error", "It did not start there.")
  end

  defp unnamed(json, _login, _one, _marks), do: json

  # As `Ontic.Domains.shown?/2`, from what `marks/1` read.
  defp shown?(one, login, marks), do: one == nil or Map.get(marks, login, :work) == one

  # Why it stopped, beside what `crashed` says. Older releases read past it.
  # That `start_error` is there at all says that Dismiss works on a failed start.
  defp broke(%{state: :failed, worker: %{error: error}}),
    do: %{"start_error" => String.slice(error || "", 0, 200)}

  defp broke(%{state: state, session: %{end_reason: reason}})
       when state in [:ended, :ended_early],
       do: if(reason in Presence.stuck_ends(), do: %{"end_reason" => reason}, else: %{})

  defp broke(_view), do: %{}

  # The reader takes idle as the end, so a worker that waits for what it started runs.
  defp worker_state(%{state: :idle, worker: %{ticket_ref: ref}}, working),
    do: if(ref in working, do: "running", else: "idle")

  defp worker_state(view, _working), do: to_string(view.state)

  defp last_action({verb, object}), do: String.trim("#{verb} #{object}")
  defp last_action(_none), do: nil

  defp newest_first(workers), do: Enum.sort_by(workers, & &1["at"], {:desc, DateTime})

  defp effective_domain_filter(focus, :all), do: focus
  defp effective_domain_filter(_focus, :none), do: :none
  defp effective_domain_filter(:all, key_focus), do: key_focus
  defp effective_domain_filter(focus, key_focus) when focus == key_focus, do: focus
  defp effective_domain_filter(_focus, _key_focus), do: :none

  defp matches_domain_filter?(_domain, :none), do: false
  defp matches_domain_filter?(domain, filter), do: DomainFocus.matches?(domain, filter)

  # Domain-filtered PR watches for peer snapshots: strict safe enums/counts/metadata
  # only (never GitHub-authored title, head_ref, or check names/URLs) so the
  # cross-machine prompt-injection wall stays intact.
  defp pr_watches_json(now, one) do
    watches =
      PrWatcher.list()
      |> Enum.filter(fn w ->
        if w.status in [:merged, :closed, :stopped] do
          ended_at = w.state_changed_at || w.updated_at || w.inserted_at
          is_nil(ended_at) or DateTime.diff(now, ended_at, :second) <= @ended_pr_window_seconds
        else
          true
        end
      end)

    domains = if one, do: Scope.watch_domains(watches)
    watches = if one, do: Enum.filter(watches, &(domains[&1.id] == one)), else: watches

    if watches == [] do
      []
    else
      target_ctx = load_pr_target_context(watches, one)

      watches
      |> Enum.map(&pr_watch_json(&1, target_ctx))
      |> Enum.sort_by(fn row ->
        {if(row["status"] in ["active", "paused", "errored"], do: 0, else: 1), row["repo_slug"],
         row["pr_number"], row["id"]}
      end)
    end
  end

  defp load_pr_target_context(watches, one) do
    agent_ids = for w <- watches, w.target_kind == :agent, uniq: true, do: w.target_ref
    thread_ids = for w <- watches, w.target_kind == :thread, uniq: true, do: w.target_ref
    worker_refs = for w <- watches, w.target_kind == :worker, uniq: true, do: w.target_ref

    threads =
      if thread_ids == [],
        do: [],
        else:
          Repo.all(
            from t in Thread,
              where: t.id in ^thread_ids,
              select: %{id: t.id, title: t.title, agent_id: t.agent_id, project_id: t.project_id}
          )

    workers =
      if worker_refs == [],
        do: [],
        else:
          Repo.all(
            from w in Worker,
              where: w.ticket_ref in ^worker_refs,
              select: %{
                ticket_ref: w.ticket_ref,
                title: w.title,
                project_id: w.project_id,
                started_by_agent_id: w.started_by_agent_id,
                icon_shape: w.icon_shape,
                icon_hue: w.icon_hue
              }
          )

    asked = for %{started_by_agent_id: "" <> _ = id} <- workers, do: id
    all_agent_ids = Enum.uniq(agent_ids ++ Enum.map(threads, & &1.agent_id) ++ asked)

    agents =
      if all_agent_ids == [],
        do: [],
        else:
          Repo.all(
            from a in Agent,
              where: a.id in ^all_agent_ids,
              select: %{
                id: a.id,
                slug: a.slug,
                kind: a.kind,
                name: a.name,
                project_id: a.project_id,
                icon_shape: a.icon_shape,
                icon_hue: a.icon_hue
              }
          )

    projects =
      Repo.all(
        from p in Project,
          select: %{id: p.id, slug: p.slug, repo_key: p.repo_key, lead_agent_id: p.lead_agent_id}
      )

    %{
      agents: Map.new(agents, &{&1.id, &1}),
      unnamed: Shared.unnamed(one, all_agent_ids),
      threads: Map.new(threads, &{&1.id, &1}),
      workers: Map.new(workers, &{&1.ticket_ref, &1}),
      projects_by_id: Map.new(projects, &{&1.id, &1}),
      projects_by_repo:
        for(
          p <- projects,
          is_binary(p.repo_key),
          slug = p.repo_key |> String.trim() |> String.downcase(),
          slug != "",
          into: %{},
          do: {slug, p.slug}
        ),
      projects_by_lead:
        for(p <- projects, is_binary(p.lead_agent_id), into: %{}, do: {p.lead_agent_id, p.slug})
    }
  end

  defp pr_watch_json(w, ctx) do
    d = if is_map(w.details), do: w.details, else: %{}
    {target_name, target_mark, target_project, target_slug} = resolve_pr_target(w, ctx)
    repo_project = ctx.projects_by_repo[String.downcase(w.repo_slug)]

    merge_state =
      case d["merge_state"] do
        ms when ms in @safe_merge_states -> ms
        _ -> nil
      end

    %{
      "id" => w.id,
      "repo_slug" => w.repo_slug,
      "pr_number" => w.pr_number,
      "domain" => w.domain && Atom.to_string(w.domain),
      "project" => repo_project || target_project,
      "target_kind" => w.target_kind && Atom.to_string(w.target_kind),
      "target_ref" => w.target_ref,
      "target_name" => target_name,
      "target_mark" => pick_json(target_mark),
      # What the page of the thread here is called by, and nil once its owner is gone.
      "target_slug" => target_slug,
      "target_gone" => is_nil(target_slug),
      "target_agent" => pr_agent_json(w, ctx),
      "status" => w.status && Atom.to_string(w.status),
      "checks_state" => w.checks_state && Atom.to_string(w.checks_state),
      "review_state" => w.review_state && Atom.to_string(w.review_state),
      "mergeable" => w.mergeable && Atom.to_string(w.mergeable),
      "head_sha" => w.head_sha,
      "wake_on" => w.wake_on || [],
      "is_draft" => d["is_draft"] == true,
      "merge_state" => merge_state,
      "required_failed" => safe_count(d["required_failed"]),
      "required_pending" => safe_count(d["required_pending"]),
      "required_passed" => safe_count(d["required_passed"]),
      "advisory_total" => safe_count(d["advisory_total"]),
      "advisory_failed" => safe_count(d["advisory_failed"]),
      "unresolved_threads" => safe_count(d["unresolved_threads"]),
      "checks_total" => safe_count(d["checks_total"]),
      "checks_shown" => safe_count(d["checks_shown"]),
      "checks_truncated" => d["checks_truncated"] == true,
      "checks_capped" => d["checks_capped"] == true,
      "review_threads_truncated" => d["review_threads_truncated"] == true,
      "has_error" => is_binary(w.error) and w.error != "",
      "last_checked_at" => w.last_checked_at,
      "checks_count" => w.checks_count,
      "checks_since" => w.checks_since,
      "last_succeeded_at" => w.last_succeeded_at,
      "state_changed_at" => w.state_changed_at,
      "times" => PrWatcher.Times.safe(d["times"]),
      "next_check_at" => w.next_check_at,
      "expires_at" => w.expires_at,
      "inserted_at" => w.inserted_at,
      "updated_at" => w.updated_at
    }
  end

  # The agent, that of the thread, or the one that started the worker, unless the link may not
  # see its own project.
  defp pr_agent_json(%{target_kind: kind, target_ref: ref}, ctx) do
    id =
      case kind do
        :agent -> ref
        :thread -> get_in(ctx.threads, [ref, :agent_id])
        :worker -> get_in(ctx.workers, [ref, :started_by_agent_id])
      end

    if (agent = ctx.agents[id]) && id not in ctx.unnamed,
      do: %{"slug" => agent.slug, "name" => agent.name}
  end

  defp resolve_pr_target(%{target_kind: :agent, target_ref: id}, ctx) do
    case ctx.agents[id] do
      %{} = a ->
        proj =
          (a.project_id && ctx.projects_by_id[a.project_id] &&
             ctx.projects_by_id[a.project_id].slug) ||
            ctx.projects_by_lead[a.id]

        {a.name, Icon.mark_for(a), proj, a.slug}

      nil ->
        {"Agent", nil, nil, nil}
    end
  end

  defp resolve_pr_target(%{target_kind: :thread, target_ref: id}, ctx) do
    case ctx.threads[id] do
      %{} = t ->
        agent = ctx.agents[t.agent_id]

        proj =
          t.project_id && ctx.projects_by_id[t.project_id] &&
            ctx.projects_by_id[t.project_id].slug

        name = Thread.display_title(t.title) || (agent && agent.name) || "Thread"
        {name, agent && Icon.mark_for(agent), proj, t.id}

      nil ->
        {"Thread", nil, nil, nil}
    end
  end

  defp resolve_pr_target(%{target_kind: :worker, target_ref: ref}, ctx) do
    case ctx.workers[ref] do
      %{} = w ->
        proj =
          w.project_id && ctx.projects_by_id[w.project_id] &&
            ctx.projects_by_id[w.project_id].slug

        {w.title || Workers.subject(ref), Icon.mark_for(w), proj, ref}

      nil ->
        {Workers.subject(ref), nil, nil, nil}
    end
  end

  defp resolve_pr_target(_watch, _ctx), do: {"Watcher", nil, nil, nil}

  defp safe_count(n) when is_integer(n) and n >= 0, do: n
  defp safe_count(_), do: 0

  # Safe running build metadata for peer parity checks (never host checkout paths).
  defp build_json do
    current = Remote.local_build()
    %{"sha" => current[:sha] || "unknown", "version" => current[:version]}
  end

  # Domain-filtered active orchestration flows for peer snapshots: safe metadata,
  # step counts and the lines a card shows (what each step is for, what it does and
  # its takeaway, each cut to one line). A link for `one` domain gets those that
  # `Scope.flow?/2` lets it know of, and no text is read of the others. Never the definition, context, whole
  # prompts, whole outputs, a tool's input or raw error text.
  defp flows_json(one) do
    # A run's context holds every answer again.
    runs =
      Repo.all(
        from r in Run,
          where: r.status in [:queued, :running],
          order_by: [desc: r.inserted_at],
          select: struct(r, ^(Run.__schema__(:fields) -- [:context]))
      )
      |> Enum.filter(&Scope.flow?(one, &1))

    if runs == [] do
      []
    else
      run_ids = Enum.map(runs, & &1.id)

      steps_by_run =
        Repo.all(
          from s in Step,
            where: s.flow_run_id in ^run_ids,
            order_by: [asc: s.stage_index, asc: s.inserted_at, asc: s.name],
            select: struct(s, ^(Step.__schema__(:fields) -- [:prompt, :output, :error])),
            select_merge: %{
              prompt: fragment("substr(?, 1, ?)", s.prompt, ^Gist.scan()),
              output: fragment("substr(?, 1, ?)", s.output, ^Gist.scan())
            }
        )
        |> Enum.group_by(& &1.flow_run_id)

      project_ids =
        runs
        |> Enum.map(& &1.project_id)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      projects =
        if project_ids == [] do
          %{}
        else
          Repo.all(
            from p in Project,
              where: p.id in ^project_ids,
              select: {p.id, %{slug: p.slug, domain: p.domain}}
          )
          |> Map.new()
        end

      runs = Enum.map(runs, &%{&1 | steps: Map.get(steps_by_run, &1.id, [])})
      activity = Ontic.Flows.activity(runs)

      Enum.map(runs, fn run ->
        steps = run.steps
        view = FlowView.present(run, activity: activity)
        proj = run.project_id && projects[run.project_id]
        domain = (proj && proj.domain) || run.domain

        stages_total =
          case steps do
            [] -> max((run.current_stage || 0) + 1, 1)
            list -> list |> Enum.map(& &1.stage_index) |> Enum.max() |> Kernel.+(1)
          end

        %{
          "id" => run.id,
          "key" => "flow:" <> run.id,
          "title" => run.title,
          "goal" => view.goal,
          "steps" => Enum.map(view.steps, &flow_step_json/1),
          "domain" => domain && Atom.to_string(domain),
          "project" => proj && proj.slug,
          "mode" => run.mode && Atom.to_string(run.mode),
          "status" => run.status && Atom.to_string(run.status),
          "current_stage" => run.current_stage || 0,
          "stages_total" => stages_total,
          "steps_total" => length(steps),
          "steps_completed" => Enum.count(steps, &(&1.status == :completed)),
          "steps_running" => Enum.count(steps, &(&1.status == :running)),
          "steps_failed" => Enum.count(steps, &(&1.status == :failed)),
          "started_at" => run.started_at,
          "inserted_at" => run.inserted_at,
          "updated_at" => run.updated_at
        }
      end)
    end
  end

  defp flow_step_json(step) do
    %{
      "id" => step.id,
      "name" => step.name,
      "stage_index" => step.stage_index,
      "role" => step.role,
      "harness" => step.harness,
      "status" => step.status,
      "attempt" => step.attempt,
      "max_attempts" => step.max_attempts,
      "goal" => step.goal,
      "activity" => step.activity,
      "takeaway" => step.takeaway,
      "started_at" => step.started_at,
      "finished_at" => step.finished_at,
      "inserted_at" => step.inserted_at
    }
  end

  defp outbox_summary_json(:none) do
    %{"queued" => 0, "parked" => 0, "failed" => 0, "expired" => 0, "oldest_queued_at" => nil}
  end

  defp outbox_summary_json(filter) do
    base =
      from(o in Outbox)
      |> then(fn q ->
        case filter do
          dom when dom in [:work, :personal] -> from(o in q, where: o.sender_domain == ^dom)
          _ -> q
        end
      end)

    counts =
      Repo.all(
        from o in base,
          group_by: o.status,
          select: {o.status, count(o.id)}
      )
      |> Map.new()

    parked =
      Repo.aggregate(
        from(o in base, where: o.status == :queued and is_nil(o.next_attempt_at)),
        :count
      )

    oldest_queued_at =
      Repo.one(
        from o in base,
          where: o.status == :queued,
          select: min(o.inserted_at)
      )

    %{
      "queued" => Map.get(counts, :queued, 0),
      "parked" => parked,
      "failed" => Map.get(counts, :failed, 0),
      "expired" => Map.get(counts, :expired, 0),
      "oldest_queued_at" => oldest_queued_at
    }
  end

  # The follower's state from bin/ontic-ship --poll-live, without its shas.
  defp follower do
    path = Path.join(Ontic.Paths.state_dir(), "follow-state.json")

    with {:ok, json} <- File.read(path),
         {:ok, %{"state" => state} = data} <- Jason.decode(json) do
      %{
        "state" => state,
        "updated_at" => data["updated_at"],
        "pause_until" => data["pause_until"]
      }
    else
      _none -> nil
    end
  end

  ## Events

  def events(conn, params) do
    Enum.each(local_topics(), &Phoenix.PubSub.subscribe(Ontic.PubSub, &1))
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Fleet.Outbox.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, Watch.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, "nodes:global")
    # No local topic either, as the snapshot holds no ticket.
    Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
    # No local topic, or every reading would make each shared snapshot build again.
    if params["load"] == "1", do: Phoenix.PubSub.subscribe(Ontic.PubSub, HostTelemetry.topic())

    if FactSync.on?(),
      do:
        Enum.each(
          ["facts:global", FactSync.ask_topic()],
          &Phoenix.PubSub.subscribe(Ontic.PubSub, &1)
        )

    gone = Watch.gone_since()

    conn =
      conn
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    case chunk(conn, if(gone, do: database(gone), else: "event: ready\ndata: {}\n\n")) do
      {:ok, conn} ->
        peer = conn.assigns.peer_name
        heartbeat = Process.send_after(self(), :peer_heartbeat, heartbeat_ms())
        retry = unless gone, do: schedule_outbox_retry(nil, Outbox.next_retry_at(peer))
        # A stream that comes over the reader's own answers no questions.
        line? = params["line"] == "1"
        unless line?, do: line_opened(peer, params)

        conn =
          stream(conn, %{
            flush: nil,
            heartbeat: heartbeat,
            outbox_retry: retry,
            peer: peer,
            band: HostLoad.current().band,
            # A reader that knows the event `load` reads no snapshot for it.
            load?: params["load"] == "1",
            load: nil,
            # The load the reader knows. It has none before its first snapshot.
            told: nil,
            later: nil,
            # Whether the next `invalidate` tells of nothing but these.
            step?: false,
            artifacts: nil,
            tickets: nil,
            facts: nil
          })

        unless line? do
          Line.close(peer)
          stream_changed(peer)
        end

        conn

      {:error, _closed} ->
        conn
    end
  end

  defp line_opened(peer, params) do
    asks = asks(params["asks"])
    :ok = Line.open(peer, asks, params["operator"])
    Manager.line_opened(peer, asks)
    stream_changed(peer)
  end

  # The pages here say whether a machine that only connects to this one does so now. Nothing
  # but its stream says when it was last heard, and a page draws only what has changed.
  defp stream_changed(peer) do
    with %{} = entry <- Store.get(peer),
         true <- Instances.connects?(entry) do
      Store.update(peer, &Map.put(&1, :last_seen_at, DateTime.utc_now()))
      Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, peer, :status})
    end
  end

  # The questions the reader answers. An older release names none.
  defp asks(kinds) when is_binary(kinds), do: String.split(kinds, ",", trim: true)
  defp asks(_none), do: []

  @doc """
  The local topics a peer's event stream follows: attention, threads,
  workers, flows, pull request watches, the host catalog's scans and the CPU
  load, the updater and the marks, never `fleet`.
  """
  @spec local_topics() :: [String.t()]
  def local_topics,
    do: [
      Attention.topic(),
      Presence.topic(),
      Ontic.Env.test_topic(Workers.Server.topic()),
      HostCatalog.topic(),
      PrWatcher.topic(),
      HostLoad.topic(),
      Ontic.Updates.topic(),
      "profiles",
      Ontic.Env.test_topic("flows"),
      Ontic.Flows.live_topic()
    ]

  defp stream(conn, timers) do
    receive do
      # The web server stops and takes no new connection. The stream ends in full, and
      # the reading machine connects again as after any restart. The connection's own
      # process ends on the same message, once the response is out.
      {:EXIT, _server, :shutdown} = stop ->
        send(self(), stop)
        conn

      # The snapshot this asks for carries the load and what waits longer too, so
      # neither has anything left to say.
      :peer_flush ->
        if timers.load, do: Process.cancel_timer(timers.load)
        with {ref, _due} <- timers.later, do: Process.cancel_timer(ref)
        data = if timers.step?, do: ~s({"step":true}), else: "{}"
        # A reader with no page open leaves out the read for a step.
        told = if timers.step?, do: timers.told, else: LoadNews.now()
        timers = %{timers | flush: nil, load: nil, later: nil, step?: false, told: told}
        send_event(conn, "event: invalidate\ndata: #{data}\n\n", timers)

      :peer_heartbeat ->
        heartbeat = Process.send_after(self(), :peer_heartbeat, heartbeat_ms())
        send_event(conn, ": heartbeat\n\n", %{timers | heartbeat: heartbeat})

      :peer_outbox_retry ->
        send_event(conn, "event: outbox\ndata: {}\n\n", %{timers | outbox_retry: nil})

      # A message an agent here queued for the reading machine: it takes
      # it now (ontic.tools.remote_messages).
      {:outbox_queued, peer} when peer == timers.peer ->
        cancel_outbox_retry(timers.outbox_retry)
        send_event(conn, "event: outbox\ndata: {}\n\n", %{timers | outbox_retry: nil})

      # What agents made here changed. The event says no more than that, and the reading
      # machine asks only while a page shows it (`OnticWeb.LinkedArtifacts`).
      :peer_artifacts ->
        send_event(conn, "event: artifacts\ndata: {}\n\n", %{timers | artifacts: nil})

      # A ticket or a board here changed. As with artifacts, the event names none.
      :peer_tickets ->
        send_event(conn, "event: tickets\ndata: {}\n\n", %{timers | tickets: nil})

      {:bw_tickets_changed, _path, _ids, _sha} ->
        stream(conn, queue_tickets(timers))

      {:bw_board_state, _path, _state} ->
        stream(conn, queue_tickets(timers))

      # Facts changed here or a page asked. The reading machine opened the link, so it runs the sync.
      :peer_facts ->
        send_event(conn, "event: facts\ndata: {}\n\n", %{timers | facts: nil})

      # The reading machine says so on its pages. Back, it reads all there is again.
      {:database, :gone} ->
        send_event(conn, database(Watch.gone_since()), timers)

      {:database, :back} ->
        send_event(conn, database(nil) <> "event: ready\ndata: {}\n\n", timers)

      # A question of an agent here to the reading machine (`Ontic.Fleet.Line`).
      {:line_question, text} ->
        send_event(conn, "event: ask\ndata: #{text}\n\n", timers)

      # A request of a page here to that machine (`Ontic.Fleet.Transport.Line`).
      {:line_request, text} ->
        send_event(conn, "event: request\ndata: #{text}\n\n", timers)

      {:outbox_retry, peer, %DateTime{} = at} when peer == timers.peer ->
        retry = schedule_outbox_retry(timers.outbox_retry, at)
        stream(conn, %{timers | outbox_retry: retry})

      # The load moves every few seconds, so only a new band goes out at once. An older
      # reader hears of it by reading the whole snapshot.
      {:host_load_changed, %{band: band}} when band != timers.band ->
        timers = %{timers | band: band}
        if timers.load?, do: send_load(conn, timers), else: stream(conn, queue_flush(timers))

      {:host_load_changed, _snapshot} ->
        load = timers.load || Process.send_after(self(), :peer_load, @load_ms)
        stream(conn, %{timers | load: load})

      # The figures alone, and seldom. Who looks at them there asks for more
      # (`OnticWeb.Peer.TelemetryController`).
      {:host_telemetry_changed, :here, _reading} ->
        load = timers.load || Process.send_after(self(), :peer_load, @load_ms)
        stream(conn, %{timers | load: load})

      {:host_telemetry_changed, _linked, _reading} ->
        stream(conn, timers)

      # A load that reads as the last one would wake the pages there for nothing.
      :peer_load when timers.load != nil ->
        cond do
          timers.told && not LoadNews.news?(timers.told, LoadNews.now()) ->
            stream(conn, %{timers | load: nil})

          timers.load? ->
            send_load(conn, timers)

          true ->
            stream(conn, queue_flush(%{timers | load: nil}))
        end

      # These wait. Whatever else changes brings them along. A flow's step takes its next
      # tool, a pull request was checked and is as before, a worker takes its next step.
      {:flow_activity, _run_id} ->
        stream(conn, queue_later(timers, @load_ms))

      {:pr_watch_polled, _account, _at} ->
        stream(conn, queue_later(timers, @load_ms))

      {:workers, :activity, _worker} ->
        stream(conn, queue_later(timers, @activity_ms))

      :peer_later when timers.later != nil ->
        stream(conn, queue_flush(%{timers | later: nil, step?: timers.flush == nil}))

      message ->
        timers = if artifacts?(message), do: queue_artifacts(timers), else: timers
        timers = if FactSync.changed?(message), do: queue_facts(timers), else: timers
        if FactSync.asked?(message, timers.peer), do: send(self(), :peer_facts)

        if local_change?(message),
          do: stream(conn, queue_flush(%{timers | step?: false})),
          else: stream(conn, timers)
    end
  end

  defp artifacts?({:ledger_changed, %{tables: tables}}), do: "nodes" in tables
  defp artifacts?(_other), do: false

  # Once per burst.
  defp queue_artifacts(%{artifacts: nil} = timers),
    do: %{timers | artifacts: Process.send_after(self(), :peer_artifacts, @artifacts_ms)}

  defp queue_artifacts(timers), do: timers

  defp queue_tickets(%{tickets: nil} = timers),
    do: %{timers | tickets: Process.send_after(self(), :peer_tickets, @tickets_ms)}

  defp queue_tickets(timers), do: timers

  defp queue_facts(%{facts: nil} = timers),
    do: %{timers | facts: Process.send_after(self(), :peer_facts, FactSync.quiet_ms())}

  defp queue_facts(timers), do: timers

  defp database(nil), do: "event: database\ndata: {}\n\n"

  defp database(since) do
    data = Jason.encode!(%{gone_since: since, needs_hand: Watch.needs_hand?()})
    "event: database\ndata: #{data}\n\n"
  end

  # The soonest of what waits counts.
  defp queue_later(%{flush: nil} = timers, ms) do
    due = System.monotonic_time(:millisecond) + ms

    case timers.later do
      {_ref, sooner} when sooner <= due ->
        timers

      later ->
        with {ref, _due} <- later, do: Process.cancel_timer(ref)
        %{timers | later: {Process.send_after(self(), :peer_later, ms), due}}
    end
  end

  defp queue_later(timers, _ms), do: timers

  defp send_load(conn, timers) do
    if timers.load, do: Process.cancel_timer(timers.load)
    data = Jason.encode!(load_json())
    timers = %{timers | load: nil, told: LoadNews.now()}
    send_event(conn, "event: load\ndata: #{data}\n\n", timers)
  end

  defp load_json do
    %{
      "host_load" => HostLoad.to_json(HostLoad.current()),
      "capacity" => Capacity.to_json(Capacity.current()),
      "telemetry" => HostTelemetry.to_json(HostTelemetry.current())
    }
  end

  defp queue_flush(%{flush: nil} = timers), do: %{timers | flush: schedule_flush()}
  defp queue_flush(timers), do: timers

  defp schedule_outbox_retry(current, nil), do: current

  defp schedule_outbox_retry({ref, current_at} = current, %DateTime{} = at) do
    if DateTime.compare(at, current_at) == :lt do
      Process.cancel_timer(ref)
      arm_outbox_retry(at)
    else
      current
    end
  end

  defp schedule_outbox_retry(nil, %DateTime{} = at), do: arm_outbox_retry(at)

  defp arm_outbox_retry(at) do
    wait = max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 1_000)
    {Process.send_after(self(), :peer_outbox_retry, wait), at}
  end

  defp cancel_outbox_retry(nil), do: :ok
  defp cancel_outbox_retry({ref, _at}), do: Process.cancel_timer(ref)

  defp send_event(conn, text, timers) do
    case chunk(conn, text) do
      {:ok, conn} -> stream(conn, timers)
      {:error, _closed} -> conn
    end
  end

  defp local_change?({:attention, _}), do: true

  # A hold that opens or settles, and a login's mark, say nothing but this.
  defp local_change?({:ledger_changed, %{tables: tables}}),
    do: Enum.any?(tables, &(&1 in ["holds", "pending_items", "profile_domains"]))

  defp local_change?({:thread_changed, _}), do: true
  defp local_change?({:host_catalog, :updated}), do: true
  defp local_change?({:pr_watch, _}), do: true
  defp local_change?({:flow_changed, _}), do: true
  defp local_change?({:flows, _}), do: true
  defp local_change?({:machine_update, _}), do: true
  defp local_change?({:update_here, _}), do: true
  defp local_change?(_other), do: false

  defp schedule_flush do
    opts = Ontic.Env.get(Ontic.Fleet, [])
    schedule = Keyword.get(opts, :schedule_flush, &Process.send_after/3)
    schedule.(self(), :peer_flush, Keyword.get(opts, :coalesce_ms, @coalesce_ms))
  end

  @doc "How often the event stream writes its heartbeat, in milliseconds: 15 s."
  @spec heartbeat_ms() :: pos_integer()
  def heartbeat_ms, do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :heartbeat_ms, @heartbeat_ms)

  ## Reads

  def project(conn, %{"slug" => slug}) do
    with %{} = project <- Projects.get_by_slug(slug, as: :owner),
         true <- project.domain in conn.assigns.peer_domains do
      json(conn, %{
        "slug" => project.slug,
        "name" => project.name,
        "kind" => project.kind,
        "domain" => project.domain,
        "description" => project.description,
        "archived" => project.archived_at != nil,
        "boards" => project_boards(project, conn.assigns.peer_domains),
        "handover" => Ontic.Handover.handover?(project),
        "workers" =>
          project.id |> Workers.list() |> workers_json(Scope.one(conn)) |> newest_first()
      })
    else
      # A project of a domain the key does not serve reads as one that is not here.
      _missing_or_outside -> opened_project(conn, slug)
    end
  end

  defp opened_project(conn, slug) do
    opened = conn |> Scope.one() |> Shared.with_link()

    case Enum.find(Map.values(opened.projects), &(&1.slug == slug)) do
      %{} = project ->
        reach = Scope.wide_reach(conn)
        whole? = match?({:opened, _only}, reach)
        workers = project.id |> Workers.list() |> workers_json(reach)

        json(
          conn,
          %{
            "slug" => project.slug,
            "name" => project.name,
            "kind" => project.kind,
            "domain" => project.domain,
            "shared" => true,
            "boards" => [],
            "handover" => false,
            "workers" => opened |> opened_workers(workers, whole?) |> newest_first()
          }
          |> Map.merge(whole_project(project, reach))
        )

      nil ->
        not_found(conn, "no project #{slug}")
    end
  end

  # The page there has its tickets, facts, decisions and timeline too.
  defp whole_project(project, {:opened, only}),
    do: %{
      "whole" => true,
      "boards" => only |> Shared.boards() |> Map.get(project.id, []) |> Enum.map(&board_json/1),
      "description" => project.description,
      "archived" => project.archived_at != nil
    }

  defp whole_project(_project, _reach), do: %{}

  # Named only. Their tickets come from OnticWeb.Peer.TicketsController.
  defp project_boards(project, domains) do
    for %{domain: domain} = board <- Ontic.Projects.BoardLinks.for_project(project),
        domain in domains,
        do: board_json(board)
  end

  defp board_json(%{slug: slug, name: name, domain: domain}),
    do: %{"slug" => slug, "name" => name, "domain" => domain}

  def messages(conn, params) do
    domains = Enum.uniq(conn.assigns[:peer_domains] || [])
    json(conn, Ontic.Search.Linked.answer(conn.assigns[:peer_name], domains, params))
  end

  def ticket(conn, %{"ref" => ref} = params) do
    key_focus = key_focus(conn.assigns[:peer_domains])
    opened = Scope.opened_ticket(conn, ref, params)

    # Which domain it reads is the one whose login a worker takes, so an opened project says the
    # link's own too.
    named? = fn %{domain: domain} ->
      match?({:ok, _ticket}, opened) or login_visible?(domain, key_focus)
    end

    found = with :none <- opened, do: lookup_ticket(key_focus, ref, params["board_key"])

    case found do
      {:ok, ticket} ->
        key = Ontic.Bw.Identity.peer_key(ticket.board)
        # A link with one domain hears that one, also where a project of the other has the ticket.
        domain = if key_focus == :all, do: Workers.ticket_domain(ticket), else: key_focus

        if is_nil(key) or (params["board_key"] != nil and params["board_key"] != key) do
          conn |> put_status(503) |> json(%{error: "Could not verify the selected board."})
        else
          json(conn, %{
            "ref" => ticket.ref,
            "title" => ticket.title,
            "description" => ticket.description,
            "board" => ticket.board,
            "board_key" => key,
            "domain" => domain,
            "project" => if(ticket.project && named?.(ticket.project), do: ticket.project.slug)
          })
        end

      {:error, :ambiguous, message} ->
        conn |> put_status(409) |> json(%{error: message})

      {:error, :unreadable, message} ->
        conn |> put_status(503) |> json(%{error: message})

      :none ->
        not_found(conn, "no ticket #{ref} on this machine's boards")
    end
  end

  # Only the boards of the domains the key serves are asked. Another one could still show
  # that it exists, as a second match or as a board that cannot be read.
  defp lookup_ticket(:none, _ref, _board_key), do: :none

  defp lookup_ticket(key_focus, ref, board_key) do
    scope =
      case key_focus do
        :all -> :all
        :work -> {:agent, :work}
        :personal -> {:domain, :personal}
      end

    Workers.Tickets.lookup_result(:owner, ref, nil, board_key: board_key, scope: scope)
  end

  defp not_found(conn, reason), do: conn |> put_status(404) |> json(%{error: reason})
end
