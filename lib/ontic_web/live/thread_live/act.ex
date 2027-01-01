defmodule OnticWeb.ThreadLive.Act do
  @moduledoc """
  What the owner's taps do to a thread, on the machine that runs it
  (ontic.web.threads.req.thread_acts).

  Both thread pages ask for an act by name. `OnticWeb.ThreadLive` runs it here.
  `OnticWeb.ThreadLive.Remote` sends it over the link, where
  `OnticWeb.Peer.OperatorController` runs it with the same words. An act this machine
  does not know answers `:unknown`, which a newer machine reads as an older Ontic.
  """

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Diagnose, Domains, Ontology, Repo, Runtime, Sessions, Threads}
  alias Ontic.Agents.{Agent, Presence}
  alias Ontic.Context.Since
  alias Ontic.Fleet.Store
  alias Ontic.Ledger.Change
  alias Ontic.Runtime.Inbox
  alias Ontic.Threads.Thread, as: Record
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.Components.Marks
  alias OnticWeb.Live.Shell
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive
  alias OnticWeb.ThreadLive.SideChat, as: SideChatLive
  alias OnticWeb.ThreadLive.{Delivery, PlaceAct, Remote, RemoteActivity, RemoteHealth, RemoteMove}
  alias OnticWeb.ThreadLive.{RemotePreview, RemoteSwarm, RemoteTabs, Thread}

  @record_acts ~w(rename suggest_name restore_name settle unsettle snooze wake archive unarchive)
  # What an agent's own chat can do too, as its row on the left rail.
  @tucks ~w(settle unsettle snooze wake)
  @no_decision "Decision not saved. Use a new topic in a project or change it in Decisions."
  @not_queued "That message is no longer queued."

  @typedoc "The thread's record or agent for an act that changes it, else what the act answers."
  @type answer :: {:ok, Record.t() | Agent.t() | map()} | {:error, String.t()} | :unknown

  @doc """
  Ends session `id` so that a fresh one goes on with its memory. `:idle` says that it had ended
  already, and words that it still runs.
  """
  @spec fresh(String.t() | nil | false) :: :ok | :idle | {:error, String.t()}
  def fresh(none) when none in [nil, false], do: :idle

  def fresh(id) do
    with {:error, _why} <- Runtime.rotate_session(id, trigger: :rotate) do
      if Runtime.whereis(id),
        do: {:error, "The session did not end, so no fresh one started. Try again."},
        else: :idle
    else
      {:ok, _rotated} -> :ok
    end
  end

  @doc """
  Runs act `name` on `thread`. `domains` holds what the asking machine may see, and
  `:all` is the owner on this one.
  """
  @spec run(Thread.t() | nil, String.t(), map(), [atom()] | :all) :: answer()
  def run(thread, name, params, domains \\ :all)

  def run(nil, _name, _params, _domains), do: {:error, "This thread is gone."}

  # Mark replies read, and its Undo (ontic.web.shell.req.mark_replies).
  def run(%Thread{kind: :chat, agent: %Agent{} = agent} = thread, "read", %{"at" => at}, _domains) do
    case time(at) do
      %DateTime{} = at -> {:ok, %{"seen" => read(agent, Thread.thread_id(thread), at)}}
      nil -> {:error, "Ontic could not read that time."}
    end
  end

  def run(
        %Thread{kind: :chat, agent: %Agent{} = agent} = thread,
        "unread",
        %{"seen" => seen},
        _domains
      ) do
    if seen = time(seen), do: unread(agent, Thread.thread_id(thread), seen)
    {:ok, %{"outcome" => "unread"}}
  end

  # A button of the Ledger or Context tab, on a row it lists (req.linked_tabs).
  def run(%Thread{} = thread, "inspector", params, domains),
    do: RemoteTabs.act(thread, params["do"], params["id"], domains)

  # Stop and send, on one waiting message or on the oldest.
  def run(thread, "send_now", params, _domains) do
    with id when is_binary(id) <- live(thread),
         mid when is_binary(mid) <- params["message_id"] || queued(id, &List.first/1) do
      broadcast(thread, :send_now)
      _ = Runtime.send_now(id, mid)
      {:ok, %{"outcome" => "sent"}}
    else
      _none -> {:error, @not_queued}
    end
  end

  # Takes the newest waiting message back into the field it came from. The answer can get
  # lost on its way to a linked machine, so the same `ref` hears the same one again.
  def run(thread, "take_back", %{"ref" => ref} = params, domains) when is_binary(ref) do
    asked = {:taken_back, thread.key, ref}

    :global.trans(
      {asked, self()},
      fn ->
        with nil <- Store.idem_get(asked),
             {:ok, _taken} = answer <-
               run(thread, "take_back", Map.delete(params, "ref"), domains) do
          Store.idem_put(asked, answer)
          answer
        end
      end,
      [node()]
    )
  end

  def run(thread, "take_back", _params, _domains) do
    with id when is_binary(id) <- live(thread),
         mid when is_binary(mid) <- queued(id, &List.last/1),
         {:ok, text} <- Thread.cancel_queued(thread, id, mid) do
      {:ok, %{"message_id" => mid, "text" => text}}
    else
      _none -> {:error, @not_queued}
    end
  end

  # Where a turn that ended early can run again, inside what the linked machine may see.
  def run(thread, "retry_list", _params, domains) do
    case ended_early(thread) do
      %{} = session ->
        %{allowed: allowed, refused: refused} = Thread.retry(thread, session)
        rows = &for row <- &1, offered?(thread, row.domain, domains), do: retry_json(row)

        {:ok, %{"allowed" => rows.(allowed), "refused" => rows.(refused)}}

      nil ->
        {:ok, %{"allowed" => [], "refused" => []}}
    end
  end

  def run(%Thread{kind: :chat} = thread, "retry", %{"pair" => pair} = params, domains)
      when is_binary(pair) do
    with [h, profile] <- String.split(pair, ":", parts: 2),
         harness when harness != nil <- Grid.harness(h),
         true <- offered?(thread, Domains.domain_of({harness, profile}), domains) do
      retry(thread, {harness, profile}, params["session_id"])
    else
      _other -> {:error, "Pick a profile this machine offers."}
    end
  end

  # Retry on the thread's row, which names no login: the thread's own, as on this machine.
  def run(%Thread{kind: :chat, version: version} = thread, "retry", params, domains)
      when not is_map_key(params, "pair") do
    pair = {version.harness, version.profile}

    if offered?(thread, Domains.domain_of(pair), domains),
      do: retry(thread, pair, params["session_id"]),
      else: {:error, "Open the thread to pick a login for it."}
  end

  # `/decide` on a linked machine's page (ontic.web.threads.req.linked_commands), and
  # Make decision on a message there, whose `side` and time name its turn.
  def run(thread, "decide", %{"text" => text, "message_id" => mid} = params, domains)
      when is_binary(text) and is_binary(mid) do
    evidence =
      Map.merge(
        %{
          "thread" => thread.slug,
          "message" => mid,
          "session" => live(thread),
          "turn" => nil,
          "via" => "command"
        },
        said_in(thread, params)
      )

    if thread.project && saves?(thread, thread.project.domain, domains) do
      with {:ok, receipt} <- decide(thread, text, evidence),
           do: {:ok, %{"value" => receipt.fact.value, "change" => receipt.change_id}}
    else
      {:error, @no_decision}
    end
  end

  def run(thread, "remember", %{"text" => said, "message_id" => mid}, domains)
      when is_binary(said) and is_binary(mid) do
    if saves?(thread, memory_domain(thread), domains),
      do: remember(thread, said, %{"message" => mid, "session" => live(thread)}),
      else: {:error, "Not saved. This project does not take changes from here."}
  end

  def run(thread, "undo_saved", %{"change" => change}, _domains) do
    with true <- saved_here?(change, thread.project),
         {:ok, _change} <- Ontology.undo(:owner, change) do
      {:ok, %{"outcome" => "undone"}}
    else
      _other -> {:error, "Not undone. It changed since. Look in Memory."}
    end
  end

  # Find in this thread: which entries hold the words, of messages this page may read anyway.
  def run(thread, "find", %{"query" => query}, _domains) when is_binary(query) do
    session = OnticWeb.ThreadLive.Remote.session(thread, live(thread))

    found =
      if session && String.length(String.trim(query)) > 1,
        do:
          ThreadLive.find_matches(
            session,
            Thread.resume_chain(session),
            String.trim(query),
            false
          ),
        else: %{matches: [], more?: false}

    {:ok, %{"ids" => Enum.map(found.matches, & &1.entry_dom_id), "more" => found.more?}}
  end

  # Which entry a message became, by the id it was sent with.
  def run(thread, "message", %{"message_id" => mid}, _domains) when is_binary(mid) do
    session = OnticWeb.ThreadLive.Remote.session(thread, live(thread))

    with %{id: id} <- session,
         %{session: ran, turn: seq} <- Thread.turn_ref(id, nil, {:sent, mid}),
         {:entry, entry} <- OnticWeb.ThreadLive.Remote.turn_entry(thread, seq, ran) do
      {:ok, %{"entry" => entry, "turn" => seq, "session" => ran}}
    else
      _none -> {:error, "That message is not in this thread's history."}
    end
  end

  # `/btw`: the page's own stream then follows the side chat (OperatorController).
  def run(thread, "side_ask", %{"question" => question}, domains) when is_binary(question) do
    with {:ok, view} <- SideChatLive.start(thread, question, self()) do
      broadcast(thread, :side_chat)
      {:ok, SideChatLive.json(view, thread, only(domains))}
    end
  end

  def run(thread, "side_close", _params, _domains) do
    if beside = SideChatLive.beside(thread), do: Ontic.Runtime.SideChat.close(beside.id)
    {:ok, %{"outcome" => "closed"}}
  end

  # Session info's Fresh session (keep memory).
  def run(thread, "fresh", _params, _domains) do
    session = OnticWeb.ThreadLive.Remote.session(thread, live(thread))

    case fresh(session && session.status != :ended && session.id) do
      :ok -> {:ok, %{"outcome" => "fresh"}}
      :idle -> {:ok, %{"outcome" => "idle"}}
      {:error, words} -> {:error, words}
    end
  end

  # Asks the live session's program for its MCP servers again. The page's stream brings the answer.
  def run(thread, "refresh_mcp", _params, _domains) do
    if id = live(thread), do: Runtime.Session.refresh_mcp(id)
    {:ok, %{"outcome" => "asked"}}
  end

  # The usage of the whole thread, which Session info asks for on a tap.
  def run(thread, "whole_usage", _params, domains) do
    reach = if is_list(domains), do: domains |> Enum.uniq() |> one() |> reach(thread)

    case thread |> Remote.session(live(thread)) |> RemoteHealth.whole_json(reach) do
      nil -> {:error, "There is no usage of the whole thread to show."}
      whole -> {:ok, whole}
    end
  end

  # Reads again which models the thread's login offers.
  def run(%Thread{kind: :chat, version: %{}} = thread, "refresh_models", _params, domains) do
    %{harness: harness, profile: profile} = OnticWeb.ThreadComponents.current_runs(thread)
    Ontic.Harness.Probe.retry()
    Ontic.Harness.Models.Catalog.refresh(harness, profile)
    shown? = domains == :all or offered?(thread, Domains.domain_of({harness, profile}), domains)

    on =
      if shown?, do: Thread.pair_label(harness, profile), else: Marks.harness_text(harness)

    {:ok, %{"on" => on}}
  end

  # The switch for the program's own MCP servers (ontic.runtime.own_servers.linked).
  # The session itself tells its pages about a server that asks again.
  def run(thread, "own_servers", %{"ask_again" => server}, _domains),
    do: OnticWeb.OwnServersSwitch.ask_again(thread, server)

  def run(thread, "own_servers", params, _domains) do
    with {:ok, _state} = saved <- OnticWeb.OwnServersSwitch.act(thread, params["pick"]) do
      broadcast(thread, :switched)
      saved
    end
  end

  # The place menu (ontic.web.threads.req.place_button).
  def run(%Thread{record: %Record{} = record} = thread, "place" <> _ = name, params, domains) do
    # A page that is open there draws the new place at once.
    case PlaceAct.run(record, name, params, &offered?(thread, &1, domains)) do
      {:ok, %Record{}} = moved ->
        broadcast(thread, :switched)
        moved

      answer ->
        one? = is_list(domains) and match?([_], Enum.uniq(domains))
        if one?, do: PlaceAct.unplaced(answer, params), else: answer
    end
  end

  # The job of a tap on a linked machine asks how its answer stands, and says how the update goes.
  def run(%Thread{record: %Record{} = record}, "card_run", params, _domains),
    do: Ontic.Jobs.UpdateHere.asked(record, params)

  # The projects the thread can move to: those a linked machine may start a thread in.
  def run(%Thread{record: %Record{} = record} = thread, "projects", _params, domains) do
    projects =
      for project <- Ontic.Projects.list(as: :owner),
          offered?(thread, project.domain, domains),
          do: %{"id" => project.id, "name" => project.name, "domain" => project.domain}

    {:ok, %{"projects" => projects, "current" => record.project_id}}
  end

  def run(%Thread{record: %Record{} = record} = thread, "attach_project", %{"id" => id}, domains)
      when is_binary(id) do
    project = Enum.find(Ontic.Projects.list(as: :owner), &(&1.id == id))

    if id == "" or (project && offered?(thread, project.domain, domains)) do
      case Threads.attach_project(record, project && project.id) do
        {:ok, moved} ->
          Shell.moved(moved)
          {:ok, moved}

        {:error, {:refused, text}} ->
          {:error, text}

        {:error, _reason} ->
          {:error, "Ontic could not move this thread. Try again."}
      end
    else
      {:error, "That project does not take this thread from here."}
    end
  end

  # The offer after Stop on a linked page, and Stop all by its helpers
  # (ontic.web.threads.req.stop_what_it_started). Only what this thread started.
  def run(%Thread{} = thread, "started", _params, domains),
    do: {:ok, %{"started" => thread |> newest() |> RemoteActivity.running(seen(thread, domains))}}

  def run(%Thread{} = thread, "stop_started", params, domains),
    do:
      {:ok,
       thread |> newest() |> RemoteActivity.stop_started(params["kind"], seen(thread, domains))}

  # Open preview on a linked page (ontic.worktrees.linked_preview_open).
  def run(%Thread{} = thread, "start_preview", params, domains),
    do: RemotePreview.start(thread, seen(thread, domains), params)

  def run(%Thread{} = thread, "look_preview", _params, domains),
    do: RemotePreview.look(thread, seen(thread, domains))

  # Stop preview on a linked page (ontic.worktrees.linked_preview).
  def run(%Thread{} = thread, "stop_preview", _params, domains),
    do: RemotePreview.stop(thread, seen(thread, domains))

  # Ask Operator on a linked page, about something that failed here
  # (ontic.web.shell.req.diagnose_thread). The same failure is sent once.
  def run(%Thread{operator?: true, agent: agent} = thread, "diagnose", params, _domains) do
    with %{} = failure <- Diagnose.from_json(params["failure"]),
         mid = Diagnose.message_id(failure),
         false <- Diagnose.sent?(agent, mid),
         {:ok, _outcome, _id} <- Delivery.send(thread, mid, Diagnose.brief(failure)) do
      {:ok, %{"outcome" => "asked"}}
    else
      true -> {:ok, %{"outcome" => "asked"}}
      nil -> {:error, "Ontic could not read what failed."}
      {:error, words} -> {:error, words}
    end
  end

  # The field and the foot of the board of a swarm it coordinates (req.linked_swarm_board).
  def run(%Thread{} = thread, "swarm_" <> does, params, domains),
    do: RemoteSwarm.act(thread, does, params, seen(thread, domains))

  # The Move into project card (ontic.web.threads.req.linked_move).
  def run(%Thread{} = thread, name, params, domains)
      when name in ["accept_move", "decline_move", "retry_move"],
      do: RemoteMove.run(thread, name, params, only(domains))

  def run(%Thread{record: %Record{id: id}}, name, params, _domains) do
    # The page may hold an older copy than the one another page saved.
    case Threads.get(id) do
      %Record{} = record -> record |> act(name, params) |> told()
      nil -> {:error, "This thread is gone."}
    end
  end

  def run(%Thread{kind: :chat, record: nil, agent: %Agent{} = agent}, name, params, _domains)
      when name in @tucks,
      do: agent |> act(name, params) |> told()

  # The same from a linked machine. An older Ontic answers :unknown to these names, where
  # it refuses the plain ones as if the chat could never do it.
  def run(%Thread{record: nil} = thread, "chat_" <> name, params, domains) when name in @tucks,
    do: run(thread, name, params, domains)

  def run(%Thread{record: nil}, name, _params, _domains) do
    if name in @record_acts, do: {:error, "This thread cannot do that."}, else: :unknown
  end

  @doc """
  Reads the reply of `agent`'s thread that ended at `at`: a later one stays unread, and a
  later visit stays. Answers the visit that stands then, which `unread/3` takes, or nil
  when there was nothing left to read.
  """
  @spec read(Agent.t(), String.t() | nil, DateTime.t()) :: DateTime.t() | nil
  def read(%Agent{} = agent, thread_id, %DateTime{} = at) do
    if Sessions.visit(agent, at, thread_id) == 1 do
      changed(agent, thread_id)
      Since.last_visit(agent, thread_id)
    end
  end

  @doc "Takes `read/3` back, unless the owner looked at the thread since."
  @spec unread(Agent.t(), String.t() | nil, DateTime.t()) :: :ok
  def unread(%Agent{} = agent, thread_id, %DateTime{} = seen) do
    with %DateTime{} = visit <- Since.last_visit(agent, thread_id),
         :eq <- DateTime.compare(visit, seen) do
      Sessions.mark_unread(agent, thread_id)
      changed(agent, thread_id)
    end

    :ok
  end

  defp changed(agent, thread_id) do
    key = if thread_id, do: {:thread, thread_id}, else: {:chat, agent.id}
    Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, key})
  end

  defp time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp time(_none), do: nil

  @doc "Saves `text` as a decision of the thread's project, with where it was said."
  @spec decide(Thread.t(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def decide(%Thread{project: %{} = project}, text, evidence) do
    title = text |> String.split(": ", parts: 2) |> hd() |> String.slice(0, 100)

    with {:error, _reason} <- Ontology.capture_agreement(:owner, project, title, text, evidence),
         do: {:error, @no_decision}
  end

  def decide(_thread, _text, _evidence), do: {:error, @no_decision}

  @doc """
  Keeps the person's own sentence, for the thread's project or for all of them
  (ontic.web.threads.req.remember). Answers its receipt, with no change to undo when the
  sentence was known already.
  """
  @spec remember(Thread.t() | nil, String.t(), map()) ::
          {:ok, %{words: String.t(), value: String.t(), change: String.t() | nil}}
          | {:error, String.t()}
  def remember(thread, said, source) do
    {type, text} = Ontic.Memory.parse(said)
    locator = Map.reject(Map.put(source, "thread", thread && thread.slug), &is_nil(elem(&1, 1)))

    attrs = %{
      text: text,
      type: type,
      project: thread && thread.project,
      domain: memory_domain(thread),
      sources: [%{kind: :manual, title: "Said in chat", excerpt: text, locator: locator}]
    }

    case Ontic.Memory.remember(:owner, attrs) do
      {:ok, %{fact: fact} = kept} ->
        known = if kept.outcome == :merged, do: "Known already", else: "Remembered"
        words = "#{known} as a #{Ontic.Memory.type(fact)}"
        {:ok, %{words: words, value: fact.value, change: kept[:change_id]}}

      {:error, text} when is_binary(text) ->
        {:error, text}

      {:error, :invalid_agreement} ->
        {:error, "Not saved. The sentence looks like it holds a secret."}

      {:error, _reason} ->
        {:error, "Not saved. Try again."}
    end
  end

  defp memory_domain(%{project: %{domain: domain}}), do: domain
  defp memory_domain(%{record: %{} = record}), do: Threads.domain(record)

  defp memory_domain(%{agent: agent}) do
    version = Agents.current_version(agent)
    Domains.domain_of({version.harness, version.profile})
  end

  defp memory_domain(_none), do: :personal

  # Undo from a linked machine takes back what was saved for this thread's project, and in
  # a thread without one only what is for no project. Nothing else that was ever changed.
  defp saved_here?(change, project) do
    rows = from r in "change_rows", where: r.table_name == "facts"

    rows =
      if project,
        do: from(r in rows, where: r.project_id == type(^project.id, Ecto.UUID)),
        else: from(r in rows, where: is_nil(r.project_id))

    with {:ok, id} <- Ecto.UUID.cast(change),
         %{actor_kind: :owner, reason: reason} <- Repo.get(Change, id),
         true <- String.starts_with?(reason, ["Recorded a project decision", "Remembered: "]) do
      Repo.exists?(from r in rows, where: r.change_id == type(^id, Ecto.UUID))
    else
      _none -> false
    end
  end

  @doc "The newest session of `thread` when it ended early, as its page draws it, or nil."
  @spec ended_early(Thread.t()) :: Ontic.Sessions.Session.t() | nil
  def ended_early(%Thread{kind: :helper} = thread), do: early(Thread.session(thread.slug))

  def ended_early(thread) do
    {session, failed_start, _receipts?} = Thread.history_sessions(thread)
    early(failed_start) || early(session)
  end

  defp early(%{status: :ended, end_reason: reason, id: id} = session) do
    if reason in Thread.turn_ends() and not (reason == :host_restarted and shipped?(id)),
      do: session
  end

  defp early(_session), do: nil

  # A release the agent shipped itself ends the turn with its own line.
  defp shipped?(id),
    do:
      Enum.any?(
        Thread.ship_receipts(id),
        &(&1[:caller_session] == id and &1[:restarted?] != false)
      )

  defp retry(thread, {harness, profile} = pair, session_id) do
    if still_ended?(thread, session_id) do
      case Thread.retry_on(thread.agent, Thread.thread_id(thread), pair) do
        {:ok, id} -> {:ok, %{"session_id" => id, "on" => Thread.pair_label(harness, profile)}}
        {:error, reason} -> {:error, Thread.start_refusal(thread, reason, Ontic.Instances.name())}
      end
    else
      {:error, "This thread is not stuck any more, so nothing ran again."}
    end
  end

  # Home's Retry names the turn it stands for. The thread's own page names none.
  defp still_ended?(_thread, nil), do: true
  defp still_ended?(thread, id), do: match?(%{id: ^id}, ended_early(thread))

  @doc "A login of `Thread.retry/2` as a linked machine reads it."
  @spec retry_json(map()) :: map()
  def retry_json(row),
    do: %{
      "harness" => to_string(row.harness),
      "profile" => row.profile,
      "label" => row.label,
      "domain" => to_string(row.domain),
      "headroom" => row[:headroom],
      # Read on a linked machine, where "this machine" would be another one.
      "reason" => row.reason && String.replace(row.reason, "this machine", Ontic.Instances.name())
    }

  # The session that carries the thread now, or did last.
  defp newest(thread) do
    session = OnticWeb.ThreadLive.Remote.session(thread, live(thread))
    session && session.id
  end

  # The one domain a link serves, or nil for one with both.
  defp only(domains) when is_list(domains) do
    case Enum.uniq(domains) do
      [domain] -> domain
      _both -> nil
    end
  end

  defp only(:all), do: nil

  defp offered?(_thread, _domain, :all), do: true
  # The login a thread runs on opens nothing more to a link with one domain.
  defp offered?(_thread, domain, [only]), do: domain == only
  defp offered?(thread, domain, domains), do: domain in [Thread.domain(thread) | domains]

  # What the link reads this thread by. Its route has checked that it may see it.
  defp seen(thread, domains), do: domains |> only() |> reach(thread)

  # What the owner says in a thread of a project they opened to the link belongs to that project.
  defp saves?(thread, domain, domains),
    do:
      offered?(thread, domain, domains) or
        (thread.project != nil and match?({:opened, _only}, reach(only(domains), thread)))

  defp said_in(thread, %{"side" => side, "at" => at}) when side in ["you", "run"] do
    session = OnticWeb.ThreadLive.Remote.session(thread, live(thread))
    side = if side == "you", do: :prompt, else: :reply

    with "" <> _ <- at,
         {:ok, at, _offset} <- DateTime.from_iso8601(at),
         %{session: id, turn: turn} <- Thread.turn_ref(session && session.id, at, side) do
      %{"session" => id, "turn" => turn, "via" => "menu"}
    else
      _none -> %{"session" => session && session.id, "via" => "menu"}
    end
  end

  defp said_in(_thread, _params), do: %{}

  defp live(%Thread{key: {:session, id}}), do: if(Runtime.live?({:session, id}), do: id)
  defp live(%Thread{key: key}), do: Runtime.lookup(key)

  # The one domain of a link, nil for one with both. A link that has none sees nothing.
  defp one([]), do: :none
  defp one([only]), do: only
  defp one(_both), do: nil

  # A thread of the other domain comes this far only when its project is open to the link.
  defp reach(only, _thread) when only in [nil, :none], do: only

  defp reach(only, thread),
    do: if(Scope.thread_domain(thread) == only, do: only, else: {:opened, only})

  defp queued(id, pick) do
    rows = for row <- Inbox.waiting(id), row.by == :owner, is_binary(row.text), do: row.message_id
    pick.(rows)
  end

  defp broadcast(thread, message) do
    topic = Thread.topic(thread)
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, message})
  end

  defp act(record, "rename", %{"title" => title} = params) do
    attrs = params |> Map.take(["description"]) |> Map.put("title", title)

    with {:error, _reason} <- Threads.update(record, attrs, by: :owner) do
      {:error,
       "Ontic could not rename this thread. Keep the description to #{Record.description_max()}."}
    end
  end

  defp act(record, "suggest_name", _params) do
    case Ontic.House.name_thread(record, force: true) do
      {:ok, named} -> {:ok, named}
      {:error, why} when is_binary(why) -> {:error, "No name suggested. " <> why}
      _none -> {:error, "No name suggested. Try again later."}
    end
  end

  defp act(record, "restore_name", params),
    do: Threads.restore_title(record, params["title"], params["source"])

  defp act(%Agent{} = agent, "settle", _params), do: Agents.settle(agent)
  defp act(%Agent{} = agent, "unsettle", _params), do: Agents.unsettle(agent)
  defp act(%Agent{} = agent, "wake", _params), do: Agents.unsnooze(agent)
  defp act(record, "settle", _params), do: Threads.settle(record)
  defp act(record, "unsettle", _params), do: Threads.unsettle(record)
  defp act(record, "wake", _params), do: Threads.wake(record)

  defp act(record, "snooze", params) do
    with {:ok, until} <- until(params),
         {:ok, record} <- snooze(record, until) do
      {:ok, record}
    else
      :error -> {:error, "Pick a day and time to snooze this thread."}
      {:error, :past} -> {:error, "Pick a time still ahead to snooze this thread."}
      {:error, _reason} = refused -> refused
    end
  end

  defp act(record, "archive", _params), do: Threads.archive(record)
  defp act(record, "unarchive", _params), do: Threads.unarchive(record)
  defp act(_record, _name, _params), do: :unknown

  defp snooze(%Agent{} = agent, until), do: Agents.snooze(agent, until)
  defp snooze(record, until), do: Threads.snooze(record, until)

  # Another machine names the moment, since "tomorrow at 9" is by the clock the owner reads.
  defp until(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, until, _offset} -> {:ok, until}
      _other -> :error
    end
  end

  defp until(params), do: Threads.snooze_until(params["pick"] || params["until"] || "")

  # `Ontic.Agents` tells every page itself.
  defp told({:ok, %Agent{}} = done), do: done

  defp told({:ok, record} = done) do
    Shell.moved(record)
    done
  end

  defp told({:error, why} = refused) when is_binary(why), do: refused
  defp told({:error, :not_tuckable}), do: {:error, "This chat always stays in the sidebar."}
  defp told({:error, _reason}), do: {:error, "Ontic could not save that. Try again."}
  defp told(:unknown), do: :unknown

  @doc "What a linked machine's page draws of an agent's own chat that can settle, else nil."
  @spec chat_json(Thread.t() | Agent.t()) :: map() | nil
  def chat_json(%Agent{} = agent) do
    if Agents.tuckable?(agent),
      do: %{
        "settled_at" => agent.settled_at,
        "snoozed_until" => agent.snoozed_until,
        "pinned_at" => agent.pinned_at
      }
  end

  def chat_json(%Thread{kind: :chat, record: nil, agent: %Agent{} = agent}), do: chat_json(agent)
  def chat_json(_thread), do: nil

  @doc """
  What a linked machine's page draws of the record. A link that serves `only` one domain reads its
  folders by their names.
  """
  @spec json(Record.t() | nil, atom()) :: map() | nil
  def json(record, only \\ nil)
  def json(nil, _only), do: nil

  def json(record, only) when only != nil do
    away =
      with %{"words" => "" <> words} = away <- record.away,
           do: %{away | "words" => Ontic.Paths.names_only(words)}

    json(%{
      record
      | folder: record.folder && Threads.Place.name(record.folder),
        worktree: record.worktree && Threads.Place.name(record.worktree),
        away: away
    })
  end

  def json(record, nil),
    do:
      Map.new(
        ~w(id title title_source description settled_at snoozed_until pinned_at archived_at
           project_id folder worktree worktree_state away)a,
        &{to_string(&1), Map.get(record, &1)}
      )
end
