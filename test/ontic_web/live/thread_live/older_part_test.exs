defmodule OnticWeb.ThreadLive.OlderPartTest do
  # A click on the strip opens an older conversation of the thread in one read, and Show newer
  # goes on over the end of each into the next, down to what happens now.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.older_part"

  import Ontic.ClaudeTranscript
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FakeHarness, Projects, Repo, Runtime, Threads, ToolsHelpers}
  alias Ontic.Holds.Hold
  alias Ontic.Sessions.{Session, Turn}
  alias OnticWeb.ThreadLive.Thread

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FakeHarness.setup()
    # The stored conversations are read from disk, the live one runs the fake program.
    FakeHarness.put_env(Ontic.Harness, modules: %{codex: FakeHarness})
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    slug = "older-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: slug, slug: slug, domain: :work})
    {:ok, thread} = Threads.create(project, %{title: "Crane slots", harness: "codex"}, by: :owner)
    %{thread: thread, project: project, start: DateTime.add(DateTime.utc_now(), -2, :day)}
  end

  # A session that stores the prompts `from` to `to`, a minute apart, begun `hour` hours in.
  defp stored!(c, hour, range, attrs \\ %{}) do
    at = DateTime.add(c.start, hour, :hour)
    agent = Agents.get(c.thread.agent_id)

    {harness_id, pointer} =
      for n <- range do
        time = DateTime.to_iso8601(DateTime.add(at, n, :minute))
        [prompt("Question #{n}.", time, "u-#{n}"), said("a-#{n}", "Answer #{n}.", time)]
      end
      |> List.flatten()
      |> write!()

    session =
      Repo.insert!(
        struct!(
          %Session{
            kind: :chat,
            agent_id: agent.id,
            agent_version_id: Agents.current_version(agent).id,
            project_id: c.project.id,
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
          attrs
        )
      )

    for {n, seq} <- Enum.with_index(range, 1) do
      Repo.insert!(%Turn{
        session_id: session.id,
        seq: seq,
        by: :owner,
        started_at: DateTime.add(at, n, :minute)
      })
    end

    session
  end

  # Three conversations of 30, 25 and 3 turns, with a session between that stored nothing.
  defp three!(c) do
    first = stored!(c, 0, 1..30)
    stored!(c, 5, [])
    second = stored!(c, 10, 31..55)
    third = stored!(c, 20, 56..58, %{handoff_from_id: second.id})
    [first, second, third]
  end

  defp open!(c) do
    {:ok, view, _html} = live(c.conn, ~p"/chat/#{c.thread.id}")
    settle(view)
    view
  end

  defp settle(view), do: for(_ <- 1..4, do: render_async(view, 10_000))

  defp click!(view, turn) do
    render_hook(view, "go_to_turn", %{"n" => turn - 1})
    settle(view)
    id = "entry-you-s-u-#{turn}"
    assert_push_event(view, "thread-turn:reveal", %{id: ^id})
    assert turn in questions(view)
  end

  defp newer!(view) do
    render_hook(view, "show_newer", %{})
    settle(view)
  end

  defp entries(view, selector) do
    view |> render() |> LazyHTML.from_document() |> LazyHTML.query("#entries " <> selector)
  end

  defp questions(view) do
    for {_tag, _attrs, _children} = node <- LazyHTML.to_tree(entries(view, "[data-entry=you]")),
        [_, n] <- [Regex.run(~r/Question (\d+)\./, LazyHTML.text(LazyHTML.from_tree([node])))],
        do: String.to_integer(n)
  end

  defp messages(view) do
    for id <- view |> entries("> *") |> LazyHTML.attribute("id"),
        id =~ ~r/^entry-(you|msg|run)-/,
        do: id
  end

  defp older?(view), do: has_element?(view, "#thread-body[data-has-newer=true]")
  defp earlier(view, n), do: has_element?(view, "#thread-body[data-earlier-turns='#{n}']")

  test "one read opens the turn, and Show newer goes down over each border", c do
    [_first, second, _third] = three!(c)
    view = open!(c)
    assert questions(view) == [56, 57, 58]
    refute older?(view)

    click!(view, 15)
    assert questions(view) == Enum.to_list(5..25)
    assert older?(view)
    assert earlier(view, 4)
    refute has_element?(view, "#toast-error")

    newer!(view)
    assert questions(view) == Enum.to_list(5..30)
    assert older?(view)

    # Up is still the first conversation, wherever the page ends.
    render_hook(view, "show_earlier", %{})
    settle(view)
    assert List.first(questions(view)) == 1
    assert earlier(view, 0)

    # The next one that holds something comes, from its start.
    newer!(view)
    assert questions(view) == Enum.to_list(1..41)
    newer!(view)
    newer!(view)
    if older?(view), do: newer!(view)
    assert questions(view) == Enum.to_list(1..58)
    refute older?(view)
    refute has_element?(view, "#show-newer")
    # The line where a conversation took over from another stands between the two.
    assert [divided] = view |> entries("[data-continuity-from]") |> LazyHTML.to_tree()
    assert {_, attrs, _} = divided
    assert {"data-continuity-from", second.id} in attrs
  end

  @tag spec: "ontic.web.threads.req.earlier_history"
  test "one click passes over the sessions that stored nothing, up to its limit", c do
    [first, _last] = after_empty!(c, 4)
    view = open!(c)
    assert questions(view) == [31]

    earlier!(view)
    assert questions(view) == Enum.to_list(21..31)
    # Each line where a session took over is there, up to the one after the first.
    froms =
      view |> entries("[data-continuity-from]") |> LazyHTML.attribute("data-continuity-from")

    assert length(froms) == 5 and hd(froms) == first.id

    # One read each, so a click ends after 20 of them and the next goes on.
    Repo.delete_all(Turn)
    Repo.delete_all(Session)
    after_empty!(c, 23)
    view = open!(c)
    earlier!(view)
    assert questions(view) == [31]
    assert has_element?(view, "#show-earlier:not([disabled])")
    earlier!(view)
    assert questions(view) == Enum.to_list(21..31)
  end

  # One click can be many reads, each begun as the one before it lands. The button is free
  # again after the last.
  defp earlier!(view) do
    render_hook(view, "show_earlier", %{})
    assert eventually(fn -> not has_element?(view, "#show-earlier[disabled]") end, 20_000)
  end

  # Thirty turns, then `n` sessions that died before they answered, then one turn more.
  defp after_empty!(c, n) do
    first = stored!(c, 0, 1..30)

    previous =
      Enum.reduce(1..n, first, fn k, previous ->
        c
        |> stored!(k, [], %{handoff_from_id: previous.id, end_reason: :crashed})
        |> Ecto.Changeset.change(pointer: nil, harness_session_id: nil)
        |> Repo.update!()
      end)

    [first, stored!(c, n + 1, 31..31, %{handoff_from_id: previous.id})]
  end

  test "a click goes back to the newest conversation, and a reload opens it", c do
    three!(c)
    view = open!(c)
    click!(view, 2)
    assert List.first(questions(view)) == 1
    refute has_element?(view, "#show-earlier")

    click!(view, 57)
    assert questions(view) == [56, 57, 58]
    refute older?(view)
    assert earlier(view, 55)

    click!(view, 40)
    assert older?(view)
    assert questions(open!(c)) == [56, 57, 58]
  end

  test "a running turn stays out of an older part and stands at the end of the thread", c do
    three!(c)
    id = start!(c)
    view = open!(c)
    render_hook(view, "send", %{"text" => "!reply Tide is in.", "message_id" => "live-1"})
    await_event(id, {:turn_done, _})
    settle(view)
    assert render(view) =~ "Tide is in."

    click!(view, 20)
    refute render(view) =~ "Tide is in."

    # The program keeps the turn that ended, and works on another while they read far up.
    at = DateTime.to_iso8601(DateTime.utc_now())

    FakeHarness.put_env(FakeHarness,
      history: [
        %{role: :user, message_id: "h-1", text: "!reply Tide is in.", at: at},
        %{role: :assistant, message_id: "h-2", text: "Tide is in.", at: at, tools: []}
      ]
    )

    Runtime.send_message(id, "live-2", "!reply Tide is out.\n!hang")
    await_event(id, {:message_done, _})
    settle(view)
    refute render(view) =~ "Tide is out."
    assert older?(view)

    for _ <- 1..8, older?(view), do: newer!(view)
    refute older?(view)
    assert questions(view) |> Enum.take(-6) == Enum.to_list(53..58)
    text = view |> entries("> *") |> LazyHTML.text()
    assert [_, after_58] = String.split(text, "Answer 58.")
    assert after_58 =~ ~r/Tide is in\..*Tide is out\./s

    # It holds what a page that opens now holds, and goes on there.
    fresh = messages(open!(c))
    assert Enum.take(messages(view), -length(fresh)) == fresh
    Runtime.stop_turn(id)
    await_event(id, {:turn_done, _})
    settle(view)
    assert has_element?(view, "#entries [id^=entry-run-m-fm-]")
  end

  test "a message from an older part takes the page to the end of the thread", c do
    three!(c)
    id = start!(c)
    view = open!(c)
    click!(view, 20)

    render_hook(view, "send", %{"text" => "!reply Got it.", "message_id" => "live-3"})
    await_event(id, {:turn_done, _})
    settle(view)
    refute older?(view)
    refute 20 in questions(view)
    assert has_element?(view, "#entries [data-entry=you]", "!reply Got it.")
    assert render(view) =~ "Got it."
  end

  test "a question that waits stays last on the page, and Find goes to the newest conversation",
       c do
    [_first, _second, third] = three!(c)

    n = System.unique_integer([:positive])

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Asked", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :ask,
           status: :pending,
           agent_id: third.agent_id,
           session_id: third.id,
           project_id: c.project.id,
           tool: "Bash",
           target: "Bash",
           payload: %{}
         })}
      end)

    view = open!(c)
    click!(view, 15)
    ask = "entry-ask-" <> Hold.ref(n)

    for _ <- 1..2 do
      assert ^ask = view |> entries("> *") |> LazyHTML.attribute("id") |> List.last()
      newer!(view)
    end

    render_hook(view, "find_open", %{})
    render_hook(view, "find", %{"find" => %{"q" => "Answer 57"}})
    settle(view)
    assert questions(view) == [56, 57, 58]
    refute older?(view)
  end

  defp start!(c) do
    {:ok, id} =
      Runtime.start_session(Agents.get(c.thread.agent_id), thread_id: c.thread.id)

    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    assert [^id | _] = id |> Thread.session() |> Thread.resume_chain()
    id
  end
end
