defmodule OnticWeb.MessageReferenceTest do
  # A message's reference (MSG_REF_HANDOFF1): Copy reference names the
  # session that ran the turn and its seq, across a harness switch too, and
  # /chat/<thread>?turn=<seq>&session=<id> lands on that turn, loading the
  # window back to it when it is paged out.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.ClaudeTranscript
  import Ontic.RuntimeCase, only: [env_pm!: 0, env_slug: 0, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Repo, ToolsHelpers}
  alias Ontic.Holds.Hold
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.ThreadLive.{ContextMenu, Remote, RemoteActivity, Thread}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FakeHarness.setup()
    # The reader reads Claude storage through the real Claude module.
    FakeHarness.put_env(Ontic.Harness, modules: %{})
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{agent: env_pm!().agent}
  end

  @tag spec: "ontic.web.threads.req.message_reference"
  test "?turn= reveals in-window and paged-out turns, copies references, and redirects older sessions",
       %{conn: conn, agent: agent} do
    session = stored!(agent, 30)

    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=28&session=#{session.id}")
    render_async(view)
    assert_push_event(view, "thread-turn:reveal", %{id: "entry-you-s-u-28", ring: ring})
    assert ring == "p[data-bubble], details[data-brief]"

    reference = "/chat/#{env_slug()}?turn=27&session=#{session.id}"
    open_menu(view, %{"kind" => "you", "id" => "you-s-u-27", "text" => "Turn 27 asks"})
    assert has_element?(view, "#msg-ctx-reference[data-copy-here][data-copy-menu='#{reference}']")

    assert has_element?(
             view,
             "#thread-copy-link[data-copy-here][data-copy='/chat/#{env_slug()}']"
           )

    {run, _} = Enum.find(assigns(view).runs, fn {_id, run} -> run.turn == 27 end)
    open_menu(view, %{"kind" => "run", "id" => run})
    assert has_element?(view, "#msg-ctx-reference[data-copy-menu='#{reference}']")

    # Turn 4 sits before the first window of ten: one load reaches it.
    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=4&session=#{session.id}")
    render_async(view)
    assert eventually(fn -> assigns(view).turn_target == nil end, 5_000)
    render_async(view)
    assert_push_event(view, "thread-turn:reveal", %{id: "entry-you-s-u-4"})
    assert has_element?(view, "#entry-you-s-u-4")

    # A number no turn can have opens the thread as it is.
    assert Turn.parse_seq("4") == {:ok, 4}
    for text <- ["0", "-1", "4x", "99999999999"], do: assert(Turn.parse_seq(text) == :error)
    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=99999999999")
    render_async(view)
    assert has_element?(view, "#entry-you-s-u-30")

    # The history strip reads turns the page lacks, and goes to one with one load around it.
    render_hook(view, "turn_marks", %{"from" => 1, "path" => "/chat/a"})
    render_async(view)
    assert_push_event(view, "turn-marks", %{path: "/chat/a", total: 30, marks: marks})
    assert %{n: 1, words: "Turn 2 asks", artifacts: [], stamp: "" <> _, ago: "" <> _} = hd(marks)

    assert length(marks) == 29
    refute has_element?(view, "#entry-you-s-u-5")
    render_hook(view, "go_to_turn", %{"n" => 4})
    render_async(view)
    assert eventually(fn -> assigns(view).turn_target == nil end, 5_000)
    render_async(view)
    assert_push_event(view, "thread-turn:reveal", %{id: "entry-you-s-u-5"})
    render_hook(view, "go_to_turn", %{"n" => 30})
    render_async(view)
    assert_push_event(view, "turn-elsewhere", %{n: 30})

    # A session this thread's history no longer reads opens the session reader.
    other =
      row!(agent, %{
        started_at: ~U[2026-12-08 07:00:00.000000Z],
        inserted_at: ~U[2026-12-08 07:00:00.000000Z]
      })

    turn!(other, 2, ~U[2026-12-08 07:02:00.000000Z])
    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=2&session=#{other.id}")
    assert_redirect(view, "/sessions/#{other.id}#t-2", 5_000)
  end

  @tag spec: "ontic.web.threads.req.linked_turn"
  test "a linked machine hears which entry of the pages it reads opens a turn", %{agent: agent} do
    work = Ontic.Projects.get_by_slug("triage")
    of_work = Ecto.Changeset.change(agent, project_id: work.id)
    write = fn _change -> {:ok, Repo.update!(of_work)} end
    {:ok, {_change, agent}} = Ontic.Ledger.transact({:system, :test}, "A fixture", write)
    session = stored!(agent, 30)
    Ontic.FleetStub.use_stub!()
    key = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    Ontic.FleetStub.write_key!("annex", key)

    read = fn path, params ->
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer " <> key)
      |> dispatch(
        OnticWeb.AgentEndpoint,
        :get,
        "/peer/v1/operator/threads/#{env_slug()}/#{path}",
        params
      )
    end

    ask = &read.("turns/#{&1}", &2)

    link = fn domains ->
      entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
      File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
    end

    link.(["work"])
    thread = Thread.load(env_slug())

    for seq <- [4, 28] do
      assert %{"entry" => id} = ask.(seq, %{"session" => session.id}) |> json_response(200)
      assert id == "you-s-u-#{seq}"
      assert ask.(seq, %{}) |> json_response(200) == %{"entry" => id}
      assert id in sent_ids(thread, nil)
    end

    # The history strip there reads the owner's turns from the same thread.
    marks = read.("marks", %{"from" => "28"}) |> json_response(200)
    assert %{"total" => 30, "marks" => [%{"n" => 28, "words" => "Turn 29 asks"}, _last]} = marks

    # A session the thread no longer goes on from has its own page.
    before = ~U[2026-12-08 07:00:00.000000Z]
    other = row!(agent, %{started_at: before, inserted_at: before})
    turn!(other, 2, ~U[2026-12-08 07:02:00.000000Z])
    asked = %{"session" => other.id}
    assert ask.(2, asked) |> json_response(200) == %{"session" => other.id}

    # One of the other domain reads as one that is not here.
    {:ok, project} = Ontic.Projects.create(:owner, %{name: "Quillfeather", domain: :personal})
    other |> Ecto.Changeset.change(project_id: project.id) |> Repo.update!()
    none = ask.(2, %{"session" => Ecto.UUID.generate()})
    hidden = ask.(2, asked)
    assert {hidden.status, hidden.resp_body} == {404, none.resp_body}

    for {seq, params} <- [{99, %{}}, {99_999_999_999, %{}}, {"x", %{}}, {4, %{"session" => "x"}}],
        do: assert(ask.(seq, params).status == 404)
  end

  @tag spec: "ontic.web.threads.req.turn_end_lines"
  test "each failed turn says so once, under its answer, on whatever page shows it",
       %{conn: conn, agent: agent} do
    session = stored!(agent, 30)
    failed = [4, 10, 11, 20, 21, 30]
    for seq <- failed, do: failed!(session, seq, if(seq != 4, do: "Turn #{seq} broke."))
    line = &"sys-failed-#{session.id}-#{&1}"

    under = fn ids, seq -> Enum.at(ids, Enum.find_index(ids, &(&1 =~ ~r/msg-m-#{seq}$/)) + 1) end

    # A linked machine, page by page.
    ids = sent_ids(Thread.load(env_slug()), nil)
    assert Enum.filter(ids, &(&1 =~ "sys-failed")) == Enum.map(failed, line)
    for seq <- failed, do: assert(under.(ids, seq) == line.(seq))

    # This machine, back from the end and on from turn 4.
    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}")

    assert eventually(
             fn -> has_element?(view, "#entry-" <> line.(30), "Turn 30 broke.") end,
             5_000
           )

    all!(view, "#show-earlier")
    shown = Enum.filter(rows(view), &(&1 =~ "sys-failed"))
    assert shown == Enum.map(failed, &("entry-" <> line.(&1)))

    # One from before Ontic kept the words gives no reason.
    assert has_element?(view, "#entry-" <> line.(4), "Claude ended the turn with an error")

    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=4&session=#{session.id}")
    assert eventually(fn -> has_element?(view, "#entry-" <> line.(4)) end, 5_000)
    refute has_element?(view, "#entry-" <> line.(30))
    all!(view, "#show-newer")
    shown = Enum.filter(rows(view), &(&1 =~ "sys-failed"))
    assert shown == Enum.map(failed, &("entry-" <> line.(&1)))
  end

  @tag spec: "ontic.web.threads.req.kept_plan"
  test "a stopped turn shows its last list after a reload, and a linked machine reads it",
       %{conn: conn, agent: agent} do
    session = stored!(agent, 3)
    row = &Repo.get_by!(Turn, session_id: session.id, seq: &1)
    steps = for s <- ~w(done in_progress pending), do: %{"content" => "It is #{s}", "status" => s}

    for {seq, steps} <- [{1, nil}, {2, steps}, {3, nil}] do
      ended_at = DateTime.add(row.(seq).started_at, 30)
      row.(seq) |> Ecto.Changeset.change(ended_at: ended_at, plan: steps) |> Repo.update!()
    end

    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}")
    render_async(view)
    assert [run] = for({_id, %{plan: [_ | _]} = run} <- assigns(view).runs, do: run)
    assert run.turn == 2
    line = "#entry-#{run.id} a[aria-controls], ##{run.id}-evidence"
    assert has_element?(view, line, "Stopped at step 2 of 3")

    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?evidence=#{run.id}")
    render_async(view)
    assert has_element?(view, "#activity-plan h3", "Stopped at step 2 of 3")
    assert has_element?(view, "#activity-plan li[data-status=in_progress]", "It is in_progress")

    thread = Thread.load(env_slug())
    {page, _state, _id} = Remote.page(thread, limit: 9)

    assert ["Evidence · Stopped at step 2 of 3"] =
             for(%{"type" => "run", "label" => label} <- page["entries"], label, do: label)

    json = thread |> RemoteActivity.turn(run.id, nil) |> Jason.encode!() |> Jason.decode!()
    assert RemoteActivity.run(json, "studio").plan == run.plan
  end

  defp failed!(session, seq, words) do
    {:ok, at, 0} = DateTime.from_iso8601("2026-12-09T07:#{pad(seq)}:30.000000Z")

    Repo.get_by!(Turn, session_id: session.id, seq: seq)
    |> Ecto.Changeset.change(ended_at: at, stop_reason: "turn_error", stop_detail: words)
    |> Repo.update!()
  end

  defp all!(view, button) do
    render_async(view)

    if has_element?(view, button) do
      view |> element(button) |> render_click()
      all!(view, button)
    end
  end

  # The entries of every page, as a linked machine reads them.
  defp sent_ids(thread, before) do
    {page, _state, _id} = Remote.page(thread, limit: 7, before: before)
    # A turn that called nothing goes out only when it cited a fact.
    {entries, _facts} = Remote.with_facts(page["entries"], :work)
    ids = Enum.map(entries, & &1["id"])
    if page["cursor"], do: sent_ids(thread, page["cursor"]) ++ ids, else: ids
  end

  # Each turn has `replies` messages, so ten of them are more than the page keeps.
  @tag spec: "ontic.web.threads.req.message_reference"
  test "?turn= shows the turn it names also when the turns after it are long",
       %{conn: conn, agent: agent} do
    session = stored!(agent, 30, &if(&1 == 15, do: 150, else: 14))

    # Before the first window, inside it but dropped by the page, and one turn that alone is
    # more than the page keeps.
    for turn <- [8, 22, 15] do
      {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=#{turn}&session=#{session.id}")
      assert eventually(fn -> assigns(view).turn_target == nil end, 5_000)
      render_async(view)
      id = "entry-you-s-u-#{turn}"
      assert_push_event(view, "thread-turn:reveal", %{id: ^id})
      assert has_element?(view, "#" <> id)
      assert has_element?(view, "#entry-msg-m-#{turn}")
      assert has_element?(view, "#show-earlier")
      assert has_element?(view, "#show-newer")
    end
  end

  describe "?item=" do
    @describetag spec: "ontic.web.threads.req.deep_links"

    test "lands on a card at its own place, also when that is on an older page",
         %{conn: conn, agent: agent} do
      session = stored!(agent, 30, fn _turn -> 1 end, [4, 6, 28])

      for {turn, status} <- [{28, :pending}, {4, :pending}, {6, :approved}] do
        hold = hold!(session, turn, %{n: turn, status: status, tool_use_id: "call-#{turn}"})
        view = opened!(conn, "/chat/#{env_slug()}?item=#{hold.ref}")
        id = "entry-ask-" <> hold.ref

        assert_push_event(view, "thread-item:reveal", %{id: ^id})
        refute has_element?(view, "#pinned-item")
        assert has_element?(view, "#thread-body[data-centered=true]:not([data-top])")

        ids = rows(view)
        at = Enum.find_index(ids, &(&1 == id))
        assert at > Enum.find_index(ids, &(&1 == "entry-you-s-u-#{turn}"))
        assert at < Enum.find_index(ids, &(&1 == "entry-you-s-u-#{turn + 1}"))
      end
    end

    test "puts a card with no place after the newest message", %{conn: conn, agent: agent} do
      session = stored!(agent, 30)

      settled = hold!(session, 4, %{status: :approved})
      view = opened!(conn, "/chat/#{env_slug()}?item=#{settled.ref}")
      assert has_element?(view, "#entries ~ div > #pinned-item #pinned-reveal")
      assert has_element?(view, "#entry-you-s-u-30")
      refute has_element?(view, "#show-newer")
      assert has_element?(view, "#pinned-item [data-status=approved][data-marker]")
      refute has_element?(view, "#pinned-item :not([data-marker]) > button")

      waiting = hold!(session, 4, %{n: 43, status: :pending})
      view = opened!(conn, "/chat/#{env_slug()}?item=#{waiting.ref}")
      id = "entry-ask-" <> waiting.ref
      assert_push_event(view, "thread-item:reveal", %{id: ^id})
      assert List.last(rows(view)) == id
      assert has_element?(view, "#entry-you-s-u-30")
    end

    test "says at the end of the thread that nothing matches", %{conn: conn, agent: agent} do
      stored!(agent, 30)
      view = opened!(conn, "/chat/#{env_slug()}?item=h-999")
      assert has_element?(view, "#entries ~ div > #pinned-item #item-missing")
      assert has_element?(view, "#entry-you-s-u-30")
    end
  end

  # .ThreadScroll counts nothing as new and jumps to no message of theirs while newer ones
  # are missing. A failed page takes Show newer away, so the page says it itself.
  @tag spec: ["ontic.web.threads.req.last_seen_spot", "ontic.web.threads.req.last_sent_jump"]
  test "an older part of a thread says so until its newest message is there, a failed page too",
       %{conn: conn, agent: agent} do
    session = stored!(agent, 30)
    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=8&session=#{session.id}")
    assert eventually(fn -> assigns(view).turn_target == nil end, 5_000)
    render_async(view)
    assert has_element?(view, "#thread-body[data-has-newer=true]")

    FakeHarness.put_env(Ontic.Harness, modules: %{claude: FakeHarness})
    FakeHarness.put_env(FakeHarness, history: fn -> exit(:read_failed) end)
    view |> element("#show-newer") |> render_click()
    render_async(view)
    assert has_element?(view, "#retry-newer")
    refute has_element?(view, "#show-newer")
    assert has_element?(view, "#thread-body[data-has-newer=true]")

    FakeHarness.put_env(Ontic.Harness, modules: %{})
    view |> element("#retry-newer") |> render_click()
    render_async(view)

    if has_element?(view, "#show-newer") do
      view |> element("#show-newer") |> render_click()
      render_async(view)
    end

    assert has_element?(view, "#entry-you-s-u-30")
    refute has_element?(view, "#thread-body[data-has-newer]")
  end

  # A toast with a checkmark only says that something happened.
  test "a turn that is not there and a message no longer queued show as refusals",
       %{conn: conn, agent: agent} do
    session = stored!(agent, 30)

    {:ok, view, _html} = live(conn, "/chat/#{env_slug()}?turn=99&session=#{session.id}")
    render_async(view)
    assert has_element?(view, "#toast-error[role=alert]", "That turn is not in this thread's")

    render_hook(view, "send_now", %{"message_id" => "gone"})
    assert has_element?(view, "#toast-error[role=alert]", "no longer queued")
    refute has_element?(view, "#toast-info")
  end

  @tag spec: "ontic.web.threads.req.message_reference"
  test "references resolve the session across a harness switch and match delivered vs waiting prompts",
       %{agent: agent} do
    codex =
      row!(agent, %{
        harness: :codex,
        end_reason: :harness_switched,
        started_at: ~U[2026-12-09 07:00:00.000000Z]
      })

    claude = row!(agent, %{status: :running, started_at: ~U[2026-12-09 07:10:00.000000Z]})
    turn!(codex, 1, ~U[2026-12-09 07:00:05.000000Z])
    turn!(codex, 2, ~U[2026-12-09 07:04:00.000000Z])
    turn!(claude, 1, ~U[2026-12-09 07:10:05.000000Z])
    turn!(claude, 2, ~U[2026-12-09 07:11:00.000000Z])

    sent!(claude, "fast", ~U[2026-12-09 07:11:00.200000Z])
    sent!(claude, "waiting", nil)

    assigns = %{
      slug: env_slug(),
      session_id: claude.id,
      thread: %{kind: :chat, name: "Env PM", agent: agent},
      long_prompts: %{},
      links: %{known: %{}},
      msg_refs: %{
        "you-a" => {codex.id, 2, unix(~U[2026-12-09 07:04:00.300000Z])},
        "you-fast" => {claude.id, nil, unix(~U[2026-12-09 07:10:06.000000Z])},
        "you-waiting" => {claude.id, nil, unix(~U[2026-12-09 07:11:01.000000Z])}
      },
      runs: %{
        "run-a" => reply(codex.id, ~U[2026-12-09 07:04:30.000000Z]),
        "run-b" => reply(claude.id, ~U[2026-12-09 07:10:30.000000Z])
      }
    }

    old_prompt = ContextMenu.open(assigns, %{"kind" => "you", "id" => "you-a", "text" => "Hi"})
    assert %{session: id, turn: 2} = old_prompt
    assert id == codex.id

    old_reply = ContextMenu.open(assigns, %{"kind" => "run", "id" => "run-a"})

    assert ContextMenu.reference_path(old_reply, assigns) ==
             "/chat/#{env_slug()}?turn=2&session=#{codex.id}"

    new_reply = ContextMenu.open(assigns, %{"kind" => "run", "id" => "run-b"})

    assert ContextMenu.reference_path(new_reply, assigns) ==
             "/chat/#{env_slug()}?turn=1&session=#{claude.id}"

    assert %{turn: 2} =
             ContextMenu.open(assigns, %{"kind" => "you", "id" => "you-fast", "text" => "Hi"})

    assert %{turn: nil} =
             ContextMenu.open(assigns, %{"kind" => "you", "id" => "you-waiting", "text" => "Hi"})
  end

  defp reply(session, at), do: %{reply: %{text: "Done."}, session: session, at: at, turn: 1}

  defp unix(at), do: DateTime.to_unix(at, :microsecond)

  defp sent!(session, message_id, delivered_at) do
    Repo.insert!(%Ontic.Runtime.Inbox.Row{
      session_id: session.id,
      message_id: message_id,
      by: :owner,
      delivered_at: delivered_at
    })
  end

  # The Env PM's ended Claude session holding `n` stored turns, one a minute
  # from 07:01, each with its turn record and `replies` messages.
  defp opened!(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn ->
               a = assigns(view)
               a.item_target == nil and a.loading_history == nil and a.history_page != nil
             end,
             5_000
           )

    render_async(view)
    view
  end

  defp rows(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#entries > div")
    |> LazyHTML.attribute("id")
  end

  defp hold!(session, turn, attrs) do
    {:ok, at, 0} = DateTime.from_iso8601("2026-12-09T07:#{pad(turn)}:30.000000Z")
    {call, attrs} = Map.pop(attrs, :tool_use_id)
    n = attrs[:n] || 42

    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "Asked", fn _change ->
        {:ok,
         Repo.insert!(
           struct!(
             Hold,
             Map.merge(
               %{
                 n: n,
                 ref: Hold.ref(n),
                 kind: :ask,
                 agent_id: session.agent_id,
                 session_id: session.id,
                 project_id: session.project_id,
                 tool: "Bash",
                 target: "Bash",
                 payload: if(call, do: %{"tool_use_id" => call}, else: %{}),
                 inserted_at: at
               },
               attrs
             )
           )
         )}
      end)

    hold
  end

  # In the turns `calling` the agent also calls a tool, `call-<turn>`.
  defp stored!(agent, n, replies \\ fn _turn -> 1 end, calling \\ []) do
    {hsid, pointer} =
      for i <- 1..n do
        at = "2026-12-09T07:#{pad(i)}:00Z"
        more = for k <- 2..replies.(i)//1, do: said("m-#{i}-#{k}", "Step #{k}.", at)

        calls =
          if i in calling,
            do: [
              thinks_and_calls("c-#{i}", "Try it", "call-#{i}", "Bash", %{"command" => "ls"}, at),
              result("call-#{i}", "ok", at)
            ],
            else: []

        [
          prompt("Turn #{i} asks", at, "u-#{i}"),
          said("m-#{i}", "Turn #{i} answers.", at),
          calls | more
        ]
      end
      |> List.flatten()
      |> write!("msg-reference")

    session = row!(agent, %{harness_session_id: hsid, pointer: pointer})

    for i <- 1..n do
      {:ok, at, 0} = DateTime.from_iso8601("2026-12-09T07:#{pad(i)}:00Z")
      turn!(session, i, at)
    end

    session
  end

  defp pad(n), do: String.pad_leading("#{n}", 2, "0")

  defp turn!(session, seq, at) do
    at = %{at | microsecond: {elem(at.microsecond, 0), 6}}
    Repo.insert!(%Turn{session_id: session.id, seq: seq, by: :owner, started_at: at})
  end

  defp row!(agent, attrs) do
    version = Agents.current_version(agent)

    Repo.insert!(
      struct!(
        Session,
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: "opus",
            profile: "personal",
            domain: :personal,
            project_id: agent.project_id,
            status: :ended,
            end_reason: :idle,
            started_at: ~U[2026-12-09 07:00:00.000000Z],
            ended_at: ~U[2026-12-09 08:00:00.000000Z]
          },
          attrs
        )
      )
    )
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp open_menu(view, params) do
    view
    |> element("#dock-band")
    |> render_hook("msg_ctx_open", Map.merge(%{"x" => 240, "y" => 360}, params))
  end
end
