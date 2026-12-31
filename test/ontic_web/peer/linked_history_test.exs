Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.LinkedHistoryTest do
  # How far back another machine reads a thread, over the requests its page makes. They are the
  # same since the first Ontic that read a linked thread, so an older one reads as far.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_history"

  import Ontic.ClaudeTranscript
  import Ontic.WorkersHelpers, only: [insert_worker!: 1]

  alias Ontic.{Agents, FleetStub, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Context.Checkpoint
  alias Ontic.Holds.Hold
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Swarms.{Member, Post, Swarm}
  alias OnticWeb.ThreadLive.{Remote, RemoteActivity, RemoteSwarm, Thread}

  @key "over-there"
  @start ~U[2026-12-18 10:00:00.000000Z]

  @shows "mcp__ontic__thread_show_part"
  @shown Jason.encode!(%{part_ref: "p-aaaaaaaaaaaaaaaa"})
  @chart %{
    "kind" => "chart",
    "spec" => %{
      "mark" => "bar",
      "title" => "Berths by day",
      "data" => %{"values" => [%{"day" => "Mon", "n" => 3}, %{"day" => "Tue", "n" => 5}]},
      "encoding" => %{
        "x" => %{"field" => "day", "type" => "nominal"},
        "y" => %{"field" => "n", "type" => "quantitative"}
      }
    }
  }

  setup do
    ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!(heartbeat_ms: 50)
    FleetStub.write_key!("annex", @key)
    link!(["work"])
    work = project!("Harbor", :work)
    home = project!("Garden", :personal)
    agent = Agents.get("triage-pm")
    {:ok, work} = Projects.update(:owner, work, %{lead_agent_id: agent.id})
    {:ok, thread} = Threads.create(work, %{title: "Crane slots"}, by: :owner)
    %{thread: thread, agent: agent, work: work, home: home}
  end

  defp link!(domains) do
    path = Ontic.Instances.peers_path()
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp project!(name, domain) do
    slug = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})
    project
  end

  # The hour's session of the thread, which stores one prompt of the owner for each of `words`
  # and a call for it, which shows a chart where they ask for one. The first `:resumed` of them ran in the session it resumed.
  defp session!(c, hour, words, attrs \\ %{}) do
    at = DateTime.add(@start, hour, :hour)

    records =
      for {text, minute} <- Enum.with_index(words) do
        time = DateTime.to_iso8601(DateTime.add(at, minute, :minute))
        call = "c-#{hour}-#{minute}"

        [
          prompt(text, time),
          if(text =~ "chart",
            do: thinks_and_calls("t-" <> call, "Look.", call, @shows, @chart, time),
            else:
              thinks_and_calls("t-" <> call, "Look.", call, "Bash", %{"command" => "echo"}, time)
          ),
          result(call, if(text =~ "chart", do: @shown, else: "ran #{text}"), time),
          said("a-" <> call, "Done.", time)
        ]
      end

    {harness_id, pointer} = records |> List.flatten() |> write!()

    session =
      Repo.insert!(
        struct!(
          %Session{
            kind: :chat,
            agent_id: c.agent.id,
            agent_version_id: Agents.current_version(c.agent).id,
            project_id: c.work.id,
            thread_id: c.thread.id,
            domain: :work,
            harness: :claude,
            model: "claude-opus",
            profile: "work",
            status: :ended,
            end_reason: :idle,
            started_at: at,
            harness_session_id: harness_id,
            pointer: pointer
          },
          Map.delete(attrs, :resumed)
        )
      )

    for {_text, minute} <- Enum.drop(Enum.with_index(words), attrs[:resumed] || 0) do
      Repo.insert!(%Turn{
        session_id: session.id,
        seq: minute + 1,
        by: :owner,
        started_at: DateTime.add(at, minute, :minute)
      })
    end

    session
  end

  defp ask(c, rest, params \\ []) do
    path = "/peer/v1/operator/threads/#{c.thread.id}#{rest}?#{URI.encode_query(params)}"

    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{@key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, path)
    |> json_response(200)
  end

  # Every page that Show earlier asks for there, the newest first.
  defp pages(c, limit, cursor \\ nil) do
    before = if cursor, do: [before: cursor], else: []
    page = ask(c, "", [limit: limit] ++ before)
    [page | if(page["cursor"], do: pages(c, limit, page["cursor"]), else: [])]
  end

  defp words(pages) do
    for page <- Enum.reverse(pages),
        %{"type" => "you", "text" => text} <- page["entries"],
        do: text
  end

  defp marks(c), do: for(mark <- ask(c, "/marks")["marks"], do: mark["words"])

  defp cursor(id),
    do: {{:session, id, nil}, nil} |> :erlang.term_to_binary() |> Base.url_encode64()

  test "a page leads on to the conversation before, down to the thread's first turn", c do
    session!(c, 0, ["One", "Two"])
    session!(c, 1, [])
    three = session!(c, 2, ["Three"])
    session!(c, 3, ["Four"], %{handoff_from_id: three.id})

    pages = pages(c, 50)
    assert words(pages) == ["One", "Two", "Three", "Four"]
    # The session that stored nothing takes no page of its own.
    assert Enum.map(pages, & &1["earlier_turns"]) == [3, 2, 0]
    # The header stays that of the thread as it is now.
    assert pages |> Enum.map(& &1["session_id"]) |> Enum.uniq() |> length() == 1
    assert marks(c) == ["One", "Two", "Three", "Four"]

    # A page can also end inside a conversation. None comes twice.
    small = pages(c, 1)
    assert words(small) == ["One", "Two", "Three", "Four"]
    ids = for page <- small, entry <- page["entries"], do: entry["id"]
    assert ids == Enum.uniq(ids)
    assert List.last(small)["earlier_turns"] == 0

    # A call of an older conversation says what it did.
    assert %{"output" => "ran One"} = ask(c, "/calls/c-0-0")
  end

  @tag spec: "ontic.web.threads.req.remote_activity"
  test "a turn far back is found over more than one read, with its place in the session reader",
       c do
    one = session!(c, 0, ["One", "Two"])
    session!(c, 1, ["Three"], %{domain: :work})
    session!(c, 2, ["Four"])
    session!(c, 3, ["Five"])
    old = for page <- pages(c, 50), %{"type" => "run"} = run <- page["entries"], do: run["id"]
    run = List.last(old)

    # One read looks through one page of the history here.
    Ontic.TestEnv.put(:activity_windows, 1)
    assert %{"turn" => nil, "next" => "" <> _} = ask(c, "/activity", run: run)

    test = self()

    read = fn run, cursor ->
      send(test, {:read, run, cursor})
      params = for {key, "" <> _ = value} <- [run: run, before: cursor], do: {key, value}
      {:ok, ask(c, "/activity", params)}
    end

    assert {:ok, %{"turn" => turn, "helpers" => [], "at" => at}} =
             RemoteActivity.read_turn(run, nil, read)

    assert turn["id"] == run
    assert [%{"call_id" => "c-0-" <> minute}] = turn["calls"]
    seq = String.to_integer(minute) + 1
    assert turn["reader"] == %{"session" => one.id, "turn" => seq}
    assert_received {:read, ^run, nil}
    assert_received {:read, ^run, ^at}

    # Its work can go on in the background, and then it is read where it stood.
    drain = fn drain -> receive do: ({:read, _, _} -> drain.(drain)), after: (0 -> :ok) end
    drain.(drain)
    assert {:ok, %{"turn" => ^turn}} = RemoteActivity.read_turn(run, {:at, at}, read)
    assert_received {:read, nil, nil}
    assert_received {:read, ^run, ^at}
    refute_received {:read, _, _}

    # A turn that is nowhere ends the search, and so does a cursor that leads nowhere.
    assert {:ok, %{"turn" => nil}} = RemoteActivity.read_turn("run-x", nil, read)

    assert %{"turn" => nil, "next" => nil} =
             ask(c, "/activity", run: run, before: cursor(Ecto.UUID.generate()))
  end

  test "a conversation of the other domain and what came before it stay here", c do
    one = session!(c, 0, ["One"])
    two = session!(c, 1, ["Two"], %{project_id: c.home.id, handoff_from_id: one.id})
    three = session!(c, 2, ["Three"], %{handoff_from_id: two.id})
    session!(c, 3, ["Four"], %{handoff_from_id: three.id})

    pages = pages(c, 50)
    assert words(pages) == ["Three", "Four"]
    # It does not call that the start of the thread.
    assert Enum.map(pages, & &1["earlier_turns"]) == [1, nil]
    assert marks(c) == ["Three", "Four"]

    # A cursor made up over there opens nothing either.
    for id <- [one.id, two.id, Ecto.UUID.generate()] do
      assert %{"entries" => [], "cursor" => nil} = ask(c, "", limit: 50, before: cursor(id))
    end

    assert response(raw(c, "/calls/c-1-0"), 410)

    link!(["work", "personal"])
    assert words(pages(c, 50)) == ["One", "Two", "Three", "Four"]
    assert marks(c) == ["One", "Two", "Three", "Four"]
    assert %{"output" => "ran Two"} = ask(c, "/calls/c-1-0")
  end

  test "each session of a conversation counts, and a login of the other domain does", c do
    one = session!(c, 0, ["One"], %{project_id: c.home.id})
    two = session!(c, 1, ["One", "Two"], %{parent_session_id: one.id, resumed: 1})
    session!(c, 2, ["Three"], %{handoff_from_id: two.id})
    assert words(pages(c, 50)) == ["Three"]

    one = one |> Ecto.Changeset.change(project_id: nil, domain: :personal) |> Repo.update!()
    assert words(pages(c, 50)) == ["Three"]

    one |> Ecto.Changeset.change(domain: :work) |> Repo.update!()
    assert words(pages(c, 50)) == ["One", "Two", "Three"]
    assert Enum.map(pages(c, 50), & &1["earlier_turns"]) == [2, 0]
  end

  @tag spec: "ontic.web.threads.req.linked_part"
  test "the page around a turn leads up to the first turn and down to the last", c do
    one = session!(c, 0, for(n <- 1..30, do: "Turn #{n}"))
    session!(c, 1, [])
    two = session!(c, 2, for(n <- 31..55, do: "Turn #{n}"), %{handoff_from_id: one.id})
    session!(c, 3, for(n <- 56..58, do: "Turn #{n}"), %{handoff_from_id: two.id})

    # Turns of the oldest conversation, of the one between and of the newest.
    for n <- [1, 12, 30, 31, 44, 56, 58] do
      page = ask(c, "", limit: 50, turn: n - 1)
      assert Enum.find(page["entries"], &(&1["id"] == page["turn"]))["text"] == "Turn #{n}"
      assert length(page["entries"]) <= 50

      down = walk(c, page, "newer", :after)
      up = c |> walk(page, "cursor", :before) |> Enum.reverse()
      all = up ++ [page | down]
      # Every turn once and in order, with no page of the session that stored nothing.
      assert Enum.flat_map(all, &turns/1) == for(n <- 1..58, do: "Turn #{n}")
      ids = for page <- all, entry <- page["entries"], do: entry["id"]
      assert ids == Enum.uniq(ids)

      assert page["earlier_turns"] ==
               up |> Enum.flat_map(&turns/1) |> length()
    end

    # The newest page and the pages before it say nothing of a turn or of one after.
    for page <- pages(c, 50), do: refute(is_map_key(page, "newer") or is_map_key(page, "turn"))
  end

  @tag spec: "ontic.web.threads.req.linked_part"
  test "a page around a turn and one after it open only what the link may read", c do
    one = session!(c, 0, ["One"])
    two = session!(c, 1, ["Two"], %{project_id: c.home.id, handoff_from_id: one.id})
    three = session!(c, 2, ["Three"], %{handoff_from_id: two.id})
    session!(c, 3, ["Four"], %{handoff_from_id: three.id})

    # The number counts among the turns that the link reaches.
    page = ask(c, "", turn: 0)
    assert turns(page) == ["Three"]
    assert [%{"newer" => nil} = last] = walk(c, page, "newer", :after)
    assert turns(last) == ["Four"]
    assert page["cursor"] == nil and page["earlier_turns"] == nil

    # One that is not there gets the newest page, and none says a turn.
    for turn <- [2, 99, -1, "x"] do
      newest = ask(c, "", turn: turn)
      assert turns(newest) == ["Four"]
      refute is_map_key(newest, "turn") or is_map_key(newest, "newer")
    end

    # A cursor made up over there opens nothing, either way.
    for id <- [one.id, two.id, Ecto.UUID.generate()],
        at <- [{:turn, 1}, {:after, 0}, nil],
        way <- [:after, :before] do
      made_up = {{:session, id, at}, nil} |> :erlang.term_to_binary() |> Base.url_encode64()
      page = ask(c, "", [{way, made_up}])
      assert page["entries"] == [] and page["cursor"] == nil and page["newer"] == nil
    end

    link!(["work", "personal"])
    page = ask(c, "", turn: 0)
    assert turns(page) == ["One"]
    assert c |> walk(page, "newer", :after) |> Enum.flat_map(&turns/1) == ~w(Two Three Four)
  end

  @tag spec: "ontic.web.threads.req.linked_turn"
  test "a page around a turn of a session is of a conversation that the link may read", c do
    one = session!(c, 0, for(n <- 1..30, do: "Turn #{n}"))
    two = session!(c, 1, ["Later 1", "Later 2"], %{handoff_from_id: one.id})

    opens = fn page -> Enum.find(page["entries"], &(&1["id"] == page["turn"]))["text"] end
    assert opens.(ask(c, "", seq: 3, session: one.id)) == "Turn 3"
    assert opens.(ask(c, "", seq: 2, session: two.id)) == "Later 2"
    assert opens.(ask(c, "", seq: 1)) == "Later 1"

    # What names no turn that the link may read answers the newest page and no turn.
    one |> Ecto.Changeset.change(project_id: c.home.id) |> Repo.update!()

    for asked <- [[seq: 3, session: one.id], [seq: 9, session: two.id], [seq: 1, session: "x"]] do
      page = ask(c, "", asked)
      assert turns(page) == ["Later 1", "Later 2"]
      refute is_map_key(page, "turn")
    end
  end

  @tag spec: "ontic.web.threads.req.linked_part"
  test "an opened thread names no turn, and a page after one stays in the opened project", c do
    one = session!(c, 0, ["One"], %{project_id: nil})
    two = session!(c, 1, ["Two"], %{handoff_from_id: one.id})
    session!(c, 2, ["Three"], %{handoff_from_id: two.id})
    thread = Thread.load(c.thread.id)
    read = &(thread |> Remote.page([only: :personal, opened: true] ++ &1) |> elem(0))

    assert %{"entries" => _} = newest = read.(turn: 0)
    assert turns(newest) == ["Three"]
    refute is_map_key(newest, "turn")

    made_up =
      &({{:session, &1, {:turn, 1}}, nil} |> :erlang.term_to_binary() |> Base.url_encode64())

    assert read.(after: made_up.(one.id))["entries"] == []
    assert turns(read.(after: made_up.(two.id))) == ["Two"]
  end

  # The pages from `page` on that its `key` cursors name, each asked for as `way`.
  defp walk(c, page, key, way) do
    case page[key] do
      nil ->
        []

      cursor ->
        next = ask(c, "", [{:limit, 50}, {way, cursor}])
        [next | walk(c, next, key, way)]
    end
  end

  defp turns(page), do: for(%{"type" => "you", "text" => text} <- page["entries"], do: text)

  test "an opened thread reads back only what ran in the opened project", c do
    one = session!(c, 0, ["One"], %{project_id: nil})
    two = session!(c, 1, ["Two"], %{handoff_from_id: one.id})
    session!(c, 2, ["Three"], %{handoff_from_id: two.id})

    thread = Thread.load(c.thread.id)
    {page, _state, _id} = Remote.page(thread, only: :personal, opened: true)

    {before, _state, _id} =
      Remote.page(thread, only: :personal, opened: true, before: page["cursor"])

    assert words([page, before]) == ["Two", "Three"]
    assert %{"cursor" => nil, "earlier_turns" => nil} = before
  end

  # Before the newest one came a handoff from a session of the other domain, or one that names
  # none before it. What waits in the ones that stay here stays here, and so does who they asked.
  test "what a session of the other domain asks or starts stays here", c do
    link!(["work"])

    for {there, n} <-
          Enum.with_index([%{project_id: c.home.id}, %{project_id: nil, domain: :personal}]) do
      hour = n * 10
      {:ok, thread} = Threads.create(c.work, %{title: "Berths #{n}"}, by: :owner)
      c = %{c | thread: thread}
      oldest = session!(c, hour, ["Oldest chart"], there)
      empty = session!(c, hour + 1, [], there)
      before = session!(c, hour + 2, ["Before chart"], there)
      newest = session!(c, hour + 3, ["Newest chart"], %{handoff_from_id: before.id})
      assert Thread.resume_chain(newest) == [newest.id, before.id, empty.id, oldest.id]

      routes = [
        "",
        "/marks",
        "/activity",
        "/lineage",
        "/artifacts",
        "/artifacts?older=1",
        "/activity?run=run-a-c-#{hour}-0"
      ]

      told = fn -> for rest <- routes, do: raw(c, rest).resp_body end
      quiet = told.()

      for {session, k} <- [{oldest, 1}, {before, 2}] do
        for kind <- [:question, :ask], do: waits!(session, kind, "Quillfeather #{k}")

        helper =
          ToolsHelpers.session!(c.agent, %{
            kind: :helper,
            parent_session_id: session.id,
            title: "Quillfeather helper #{k}",
            domain: :personal,
            status: :ended,
            started_at: session.started_at
          })

        # It still owes its answer, so Activity has it too.
        watched = Ontic.Helpers.Watcher.key(helper.id)
        {:ok, _} = Registry.register(Ontic.Runtime.Registry, watched, nil)
      end

      # Nothing in any answer changes, so no text, no id and no count goes out.
      assert told.() == quiet
      all = Enum.join(told.()) <> Jason.encode!(pages(c, 1))
      assert all =~ "Newest"
      refute all =~ "Quillfeather"
      refute all =~ "Before"
      for %{id: id} <- [oldest, empty, before], do: refute(all =~ id)

      # So does a chart they showed, asked for by the id of its call.
      chart = fn session, at -> raw(c, "/shown/part-c-#{at}-0?session=#{session.id}").status end
      assert chart.(newest, hour + 3) == 200
      assert chart.(before, hour + 2) == 404
      assert chart.(oldest, hour) == 404
      assert raw(c, "/shown/part-c-#{hour}-0").status == 404

      # The link for both domains names who they asked.
      link!(["work", "personal"])
      assert chart.(oldest, hour) == 200
      assert raw(c, "/activity").resp_body =~ "Quillfeather helper 1"
      assert raw(c, "/lineage").resp_body =~ "Quillfeather helper 1"
      link!(["work"])
    end
  end

  @tag spec: "ontic.web.threads.req.linked_lines"
  test "a page says which worker failed, what a swarm is on, who answered and where it began",
       c do
    # The conversation before told how much it hands on.
    before = session!(c, 0, ["Before"])

    {:ok, _} =
      Checkpoint.record(%{session_id: before.id, carried_stats: %{"facts" => 3}},
        trigger: :rotate
      )

    swarm = Repo.insert!(%Swarm{goal: "prices in francs", domain: :work})
    own = Repo.insert!(%Swarm{goal: "seeds for spring", domain: :personal})

    for {handle, role} <- [{"lead", :coordinator}, {"rates", :author}, {"docs", :author}] do
      Repo.insert!(%Member{
        swarm_id: swarm.id,
        handle: handle,
        role: role,
        target_type: :worker,
        target_id: "ref-" <> handle
      })
    end

    # The third one had a session, which hit its quota.
    spent =
      ToolsHelpers.session!(c.agent, %{
        kind: :worker,
        ticket_ref: "crane-3",
        project_id: c.work.id,
        status: :ended,
        end_reason: :quota
      })

    for {ref, title, project, status} <- [
          {"crane-1", "Read the slots", c.work, :failed},
          {"crane-2", "Write the slots", c.work, :queued},
          {"crane-3", "Count the slots", c.work, :started},
          {"bed-1", "Water the beds", c.home, :failed}
        ] do
      insert_worker!(%{
        ticket_ref: ref,
        ticket_id: ref,
        title: title,
        project_id: project.id,
        board: "/srv/board",
        repo: "/srv/repo",
        queued_at: @start,
        status: status,
        session_id: if(ref == "crane-3", do: spent.id),
        error: if(status == :failed, do: "The folder is gone.\nInspect the host.")
      })
    end

    helper = Ecto.UUID.generate()
    at = &DateTime.to_iso8601(DateTime.add(@start, 60 + &1, :minute))

    answer = """
    [Ontic: Claude Opus, session #{helper}, sent this with helpers.answer. Not from Owner.]

    Claude Opus answered:

    The slots hold.

    Its thread: http://ontic.test/sessions/#{helper}
    """

    calls = [
      {"w-1", "workers_start", %{ticket_ref: "crane-1"}},
      {"w-2", "workers_start", %{ticket_ref: "crane-2"}},
      {"w-3", "workers_start", %{ticket_ref: "bed-1"}},
      {"w-4", "workers_start", %{ticket_ref: "crane-3"}},
      {"s-1", "swarm_start", %{swarm: swarm.id, members: []}},
      {"s-2", "swarm_start", %{swarm: own.id, members: []}}
    ]

    records =
      for {{call, tool, output}, n} <- Enum.with_index(calls) do
        [
          thinks_and_calls("t-" <> call, "Go.", call, "mcp__ontic__" <> tool, %{}, at.(n + 1)),
          result(call, Jason.encode!(output), at.(n + 1))
        ]
      end

    {harness_id, pointer} =
      [prompt("Start", at.(0)), records, prompt(answer, at.(9)), said("a-1", "Done.", at.(10))]
      |> List.flatten()
      |> write!()

    session!(c, 1, ["Start"], %{handoff_from_id: before.id})
    |> Ecto.Changeset.change(harness_session_id: harness_id, pointer: pointer)
    |> Repo.update!()

    lines = fn -> for %{"type" => "system"} = line <- ask(c, "")["entries"], do: line end

    assert [
             %{"text" => "Fresh session. Carried 3 facts.", "carried" => "Carried 3 facts"},
             %{"text" => "The worker Read the slots did not start. The folder is gone."} = none,
             %{"text" => "The worker Count the slots stopped early.", "open" => "crane-3"} = early,
             %{"text" => "Started a swarm of 2 agents on prices in francs"},
             %{"text" => "Claude Opus answered.", "open" => ^helper}
           ] = lines.()

    refute is_map_key(none, "open")
    assert {none["worker"], early["worker"]} == {"crane-1", "crane-3"}

    # The link for both domains hears of the worker and the swarm of the other.
    link!(["work", "personal"])
    words = Enum.map(lines.(), & &1["text"])
    assert "The worker Water the beds did not start. The folder is gone." in words
    assert "Started a swarm of 0 agents on seeds for spring" in words

    # A member whose project or machine left the swarm's domain since it joined.
    for {handle, ref, peer} <- [
          {"crane", "crane-1", nil},
          {"beds", "bed-1", nil},
          {"pier", "pier-1", "quayside"},
          {"annexed", "annex-1", "annex"}
        ] do
      Repo.insert!(%Member{
        swarm_id: swarm.id,
        handle: handle,
        role: :author,
        target_type: :worker,
        target_id: ref,
        peer: peer
      })
    end

    members = fn only ->
      Map.new(RemoteSwarm.json(swarm.id, only)["members"], &{&1["handle"], &1})
    end

    all = members.(nil)
    assert %{"title" => "Water the beds", "ref" => "bed-1"} = all["beds"]
    assert %{"machine" => "quayside", "ref" => "pier-1"} = all["pier"]

    work = members.(:work)
    assert work["crane"] == all["crane"]
    assert work["annexed"] == all["annexed"]
    assert Enum.sort(Map.keys(work["beds"])) == ["handle", "presence"]
    assert Enum.sort(Map.keys(work["pier"])) == ["handle", "presence"]

    # Nor what one of them wrote last.
    beds = Repo.get_by!(Member, swarm_id: swarm.id, handle: "beds")
    post = %Post{swarm_id: swarm.id, n: 1, by: :member, member_id: beds.id, text: "All wet."}
    Repo.insert!(post)
    assert %{"text" => "All wet."} = RemoteSwarm.json(swarm.id, nil)["newest"]
    assert RemoteSwarm.json(swarm.id, :work)["newest"] == nil

    assert raw(c, "").resp_body =~ "quayside"
    link!(["work"])
    refute raw(c, "").resp_body =~ ~r/quayside|Water the beds|pier-1/

    # A link that sees an opened project alone hears only who answered.
    {page, _state, _id} =
      c.thread.id |> Thread.load() |> Remote.page(only: :personal, opened: true)

    page = Remote.opened_json("page", page)

    assert [%{"text" => "Claude Opus answered."}] =
             for(%{"type" => "system"} = l <- page["entries"], do: l)
  end

  @tag spec: "ontic.web.threads.req.linked_pull_requests"
  test "a page says where the card of a watched pull request stands", c do
    watch = Ecto.UUID.generate()
    at = &DateTime.to_iso8601(DateTime.add(@start, 60 + &1, :minute))

    wake = """
    [Ontic: Triage PM, session #{Ecto.UUID.generate()}, sent this with pr.watch. Not from Owner.]

    PR watch: Acme/Crane#7 (state: open). Checks failed on its latest commit.
    """

    {harness_id, pointer} =
      [
        prompt("Start", at.(0)),
        thinks_and_calls("t-1", "Go.", "p-1", "mcp__ontic__pr_watch", %{}, at.(1)),
        result("p-1", Jason.encode!(%{watch: %{id: watch}}), at.(1)),
        said("a-1", "I watch it.", at.(2)),
        prompt(wake, at.(3)),
        said("a-2", "I look.", at.(4))
      ]
      |> write!()

    session!(c, 1, ["Start"])
    |> Ecto.Changeset.change(harness_session_id: harness_id, pointer: pointer)
    |> Repo.update!()

    entries = ask(c, "")["entries"]
    after! = fn type -> Enum.at(entries, Enum.find_index(entries, &(&1["type"] == type)) + 1) end

    assert %{"type" => "pull_request", "watch" => ^watch} = after!.("run")

    assert %{"type" => "pull_request", "repo" => "acme/crane", "number" => 7} = after!.("sent")

    # A link that sees an opened project alone hears of neither.
    {page, _state, _id} =
      c.thread.id |> Thread.load() |> Remote.page(only: :personal, opened: true)

    page = Remote.opened_json("page", page)
    assert page["entries"] != []
    refute Enum.any?(page["entries"], &(&1["type"] == "pull_request"))
  end

  defp waits!(session, kind, words) do
    n = System.unique_integer([:positive])

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Asked", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: kind,
           status: :pending,
           agent_id: session.agent_id,
           session_id: session.id,
           project_id: session.project_id,
           tool: words,
           target: words,
           payload: %{"question" => words, "tool_use_id" => "call-#{n}"}
         })}
      end)
  end

  defp raw(c, rest) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{@key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/operator/threads/#{c.thread.id}#{rest}")
  end
end
