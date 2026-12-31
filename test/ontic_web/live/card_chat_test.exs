defmodule OnticWeb.CardChatTest do
  # Questions on a waiting card, on Home and in the dialog of a count. Asking decides nothing, and
  # the field stands apart from the one whose words go with a button.
  # async: false -- opens holds, whose numbers two tests at once wait for on Postgres
  use OnticWeb.ConnCase, async: false

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Attention, FleetStub, Holds, TestEnv}
  alias Ontic.Attention.Row
  alias Ontic.Cards.Asks
  alias Ontic.Fleet.Remote
  alias OnticWeb.Components.CardChat

  @moduletag :attention
  @moduletag spec: "ontic.attention.card_chat"

  @slug "0193a0a0-0000-7000-8000-0000000000c3"
  @payload %{
    "topic" => "Old backups",
    "question" => "Delete them, or move them?",
    "options" => ["Move them", "Delete them"]
  }

  setup :register_and_log_in_owner

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    session = session!(seed!().pm, %{status: :waiting})

    row = %{
      agent_id: session.agent_id,
      session_id: session.id,
      project_id: session.project_id,
      turn: 1
    }

    {:ok, hold} =
      Holds.open_decision_ask(row, %{
        topic: "Batch size",
        question: "Raise it to 50?",
        options: [%{"label" => "Raise it"}, %{"label" => "Keep 25"}]
      })

    {:ok, hold: hold, card: "decision-" <> hold.ref, row: row}
  end

  defp model(answer) do
    test = self()

    TestEnv.put(Asks,
      runner: fn _pick, _system, _input ->
        send(test, {:asked, self()})
        answer.()
      end
    )
  end

  defp logins_off! do
    for harness <- [:claude, :codex],
        name <- Ontic.Domains.names(harness),
        do: {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {harness, name}, true)
  end

  defp reply(text), do: {:ok, %{text: Jason.encode!(%{reply: text}), usage: %{}}}

  defp home(conn, card) do
    {:ok, view, _html} = live(conn, "/")
    chat = "#object-#{card}-chat"

    unless has_element?(view, chat),
      do: render_click(view, "att_toggle", %{"row" => card})

    assert has_element?(view, chat)
    {view, chat}
  end

  # A page test draws no change of a component in a row of a stream, so what a chat does runs in
  # the dialog. The browser test runs it on Home too.
  defp dialog(conn, hold, card \\ nil) do
    {:ok, view, _html} = live(conn, "/")
    card = "act-" <> (card || "decision-ask-" <> hold.ref)

    view
    |> with_target("#shell-quick-act")
    |> render_click("open", %{rows: ["chat:triage-pm"], from: "x", at: hold.id})

    assert has_element?(view, "##{card}-chat-open", "Ask about this")
    refute has_element?(view, "[data-own-words] [data-card-chat]")
    view |> element("##{card}-chat-open") |> render_click()
    {view, "##{card}-chat"}
  end

  defp ask(view, chat, question),
    do: view |> element(chat <> "-talk") |> render_hook("ask", %{question: question})

  test "an answer shows by itself, and the card waits on", %{conn: conn, card: card, hold: hold} do
    model(fn -> reply("It **halves** the runs.") end)
    {view, chat} = dialog(conn, hold)
    ask(view, chat, "Why?")
    assert_receive {:asked, _pid}
    eventually(fn -> view |> element(chat) |> render() =~ "<strong>halves</strong>" end)

    assert has_element?(view, chat, "Why?")
    assert has_element?(view, "[data-card-foot]", "Keep 25")
    assert Holds.get(hold.ref).status == :pending
    refute Holds.get(hold.ref).answer

    # The next page knows of it while the chat is closed.
    {view, chat} = home(conn, card)
    assert has_element?(view, chat <> "-state", "1 answer")
  end

  test "the field stands outside of what goes with a button", %{conn: conn, card: card} do
    {view, _chat} = home(conn, card)
    assert has_element?(view, "#object-#{card} [data-own-words] .o-own-words")
    assert has_element?(view, "#object-#{card} [data-own-words] [data-send-words]")
    refute has_element?(view, "[data-own-words] [data-card-chat]")
    refute has_element?(view, "[data-card-chat] [data-own-words]")
  end

  @tag spec: "ontic.attention.card_ask_domain"
  test "where no login may answer there is no Ask, and the question goes to the agent", c do
    logins_off!()
    {:ok, view, _html} = live(c.conn, "/")
    card = "#act-decision-ask-" <> c.hold.ref <> "-chat"

    view
    |> with_target("#shell-quick-act")
    |> render_click("open", %{rows: ["chat:triage-pm"], from: "x", at: c.hold.id})

    assert has_element?(view, card <> "-open", "Ask the agent")
    view |> element(card <> "-open") |> render_click()
    refute has_element?(view, card <> "-ask")
    assert has_element?(view, card <> "-send[data-send]", "Ask the agent")
    assert has_element?(view, card <> "-off", "This machine has no")
    assert has_element?(view, card <> "-off", "which answers in its thread")
  end

  test "one that failed says so in plain words, with the program's own below", c do
    model(fn -> {:error, "it stopped with exit status 1: Error: Unknown feature flag"} end)
    {view, chat} = dialog(c.conn, c.hold)
    ask(view, chat, "Why?")
    failed = chat <> "-ask-1-failed p"
    eventually(fn -> has_element?(view, failed, "This question could not be asked.") end)
    assert has_element?(view, failed, "Claude: it stopped with exit status 1")
    # The browser puts it back into the field.
    assert has_element?(view, chat <> ~s(-talk[data-again="Why?"]))
  end

  test "Stop ends the one that runs", c do
    model(fn -> receive(do: ({Ontic.House.Runner, :stop} -> {:error, "it was stopped"})) end)
    {view, chat} = dialog(c.conn, c.hold)
    ask(view, chat, "Why?")
    assert_receive {:asked, runs}
    ref = Process.monitor(runs)
    assert has_element?(view, chat <> "-ask-1-thinking")
    view |> element(chat <> "-stop") |> render_click()
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    assert has_element?(view, chat <> "-ask-1", "Stopped.")
    assert [%{status: :stopped, reply: nil, error: nil}] = Asks.list(c.card)
  end

  test "what was read stands folded under the answer", c do
    model(fn -> reply("Twelve.") end)
    folder = Ontic.TestTmp.physical_dir!("kites")
    File.write!(Path.join(folder, "price.txt"), "12\n")
    Ontic.Repo.update_all(Ontic.Sessions.Session, set: [cwd: folder])

    {:ok, left} =
      Agent.start_link(fn -> [%{read: [%{read: "price.txt"}]}, %{reply: "Twelve."}] end)

    model(fn ->
      {:ok,
       %{
         usage: %{},
         text: Jason.encode!(Agent.get_and_update(left, fn [a | rest] -> {a, rest} end))
       }}
    end)

    {view, chat} = dialog(c.conn, c.hold)
    ask(view, chat, "What does it cost?")
    reads = chat <> "-ask-1-reads"
    eventually(fn -> has_element?(view, reads <> "[hidden]", "price.txt, lines 1 to 2") end)
    assert has_element?(view, reads <> "-toggle", "What was read (1)")
  end

  test "a held command takes questions too", c do
    {:ok, call} =
      Holds.open_tool(
        c.row,
        %Ontic.Runtime.Gate.Call{tool: "Bash", command: "rm -rf old", cwd: "/srv"},
        :delete,
        "x"
      )

    model(fn -> reply("Old rows.") end)
    {view, chat} = dialog(c.conn, call, "hold-" <> call.ref)
    ask(view, chat, "What is in it?")
    eventually(fn -> has_element?(view, chat <> "-ask-1-reply", "Old rows.") end)
    assert Holds.get(call.ref).status == :pending
  end

  test "each kind that takes a question names its card as Home does", c do
    for row <- Attention.state(cards: [], fleet: false, agents: false).rows,
        %{hold: hold} <- [row.data],
        do: assert(CardChat.for_hold(hold, nil).card == row.id)

    refute CardChat.for_row(%Row{id: "bw-1", group: :write, kind: :bw, source: :bw, title: "T"})
    linked = %{c.hold | session_id: nil}
    refute CardChat.for_hold(linked, nil).talks?
  end

  test "a linked machine without questions offers none" do
    row = %Row{
      id: "peer-annex--decision-h-1",
      group: :decide,
      kind: :decision_ask,
      source: :peer,
      title: "T"
    }

    # What it says of itself is said here with its name.
    off = "This machine has no personal login of Claude or Codex that could answer this."
    data = %{asks?: true, thread: %{slug: "s"}, instance: "annex", asks_off: off}
    chat = CardChat.for_row(%{row | data: data})
    assert chat.off == "annex has no personal login of Claude or Codex that could answer this."

    refute CardChat.for_row(%{row | data: %{asks?: false}})
    assert CardChat.for_row(%{row | data: %{asks?: true, thread: nil}})
  end

  # A linked machine whose answer to a question waits until the test gives it.
  defp late_machine! do
    test = self()

    linked!(%{}, fn conn ->
      if conn.method == "POST" do
        send(test, {:posted, conn.request_path, self()})
        receive(do: ({:answer, status, body} -> answer(conn, status, body)))
      else
        answer(conn, 200, %{"asks" => [], "waiting" => true, "digest" => "d"})
      end
    end)
  end

  defp linked!(more, answers) do
    detail = %{"hold" => %{"ref" => "h-31", "kind" => "decision_ask", "payload" => @payload}}

    item =
      Map.merge(more, %{
        "id" => "decision-h-31",
        "kind" => "decision_ask",
        "group" => "decide",
        "title" => "Waits",
        "who" => "Restore test",
        "session_id" => "s-31",
        "thread" => @slug,
        "detail" => detail,
        "digest" => Remote.digest(detail)
      })

    agent = %{
      "slug" => @slug,
      "name" => "Restore test",
      "session_id" => "s-31",
      "presence" => "idle",
      "open" => true
    }

    snapshot =
      FleetStub.snapshot()
      |> Map.merge(%{"waiting" => [item], "agents" => [agent]})
      |> put_in(["capabilities", "card_asks"], true)

    FleetStub.use_stub!(thread_backoff: [20])

    FleetStub.online!("annex", snapshot, answers)
  end

  defp answer(conn, status, body),
    do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

  # What annex says of a card it has no login for, and its answers to a machine that has one.
  defp without_login! do
    test = self()
    off = "This machine has no work login of Claude or Codex that could answer this."

    linked!(%{"asks_off" => off, "asks_domain" => "work"}, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:called, conn.method, conn.request_path, body})

      case Path.basename(conn.request_path) do
        "source" ->
          case Jason.decode!(body)["read"] do
            [] ->
              source = %{"card" => ~s({"title":"Backups"}), "conversation" => "You: 40 GB left."}
              answer(conn, 200, Map.put(source, "folders", ["/shop"]))

            [%{"read" => "size.txt"}] ->
              answer(conn, 200, %{"files" => [%{"said" => "size.txt", "text" => "12 GB"}]})
          end

        _other ->
          answer(conn, 200, %{"asks" => [], "waiting" => true, "outcome" => "sent"})
      end
    end)
  end

  defp linked_dialog(conn) do
    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#act-peer-thread-annex--" <> @slug) |> render_click()
    {view, "#act-object-peer-annex--decision-ask-h-31-chat"}
  end

  @tag spec: "ontic.attention.linked_card_asks"
  test "a login of this machine answers when the linked one has none for the card", c do
    test = self()

    TestEnv.put(Asks,
      runner: fn pick, _system, input ->
        send(test, {:asked, pick, Jason.decode!(input)})
        files = Jason.decode!(input)["files"]
        answer = if files == [], do: %{read: [%{read: "size.txt"}]}, else: %{reply: "12 GB."}
        {:ok, %{text: Jason.encode!(answer), usage: %{}}}
      end
    )

    without_login!()
    {view, chat} = linked_dialog(c.conn)
    view |> element(chat <> "-open") |> render_click()
    assert has_element?(view, chat <> "-ask")
    refute has_element?(view, chat <> "-off")

    ask(view, chat, "How large?")
    eventually(fn -> has_element?(view, chat <> "-ask-1-reply", "12 GB.") end)

    # The other machine gave the card, the conversation and the file, and was asked nothing.
    assert_received {:asked, pick, first}
    assert Ontic.Domains.domain_of({pick.harness, pick.profile}) == :work
    assert first["card"] =~ "Backups"
    assert first["conversation"] == "You: 40 GB left."
    assert first["folders"] == ["/shop"]
    assert_received {:asked, _pick, %{"files" => [%{"text" => "12 GB"}]}}

    refute_received {:called, "POST",
                     "/peer/v1/operator/approvals/decision_ask/decision-h-31/asks", _}

    assert [%{domain: :work, hold_id: nil, status: :done, reads: ["size.txt"]}] =
             Asks.list("peer-annex--decision-h-31")

    # What they send to the agent goes to its machine as before.
    view |> element(chat <> "-talk") |> render_hook("send", %{question: "Go on"})
    eventually(fn -> has_element?(view, chat <> "-sent") end)
  end

  @tag spec: "ontic.attention.card_ask_domain"
  test "where neither machine has a login there is no Ask", c do
    logins_off!()
    without_login!()
    {view, chat} = linked_dialog(c.conn)
    view |> element(chat <> "-open") |> render_click()
    assert has_element?(view, chat <> "-off", "annex has no work login")
    refute has_element?(view, chat <> "-ask")
  end

  @tag spec: "ontic.attention.linked_card_asks"
  test "a linked machine that answers late holds no page, and the words wait for it", c do
    late_machine!()
    {:ok, view, _html} = live(c.conn, "/settings")
    view |> element("#act-peer-thread-annex--" <> @slug) |> render_click()
    chat = "#act-object-peer-annex--decision-ask-h-31-chat"
    view |> element(chat <> "-open") |> render_click()
    render_async(view)

    for {event, button, waits, path, went} <- [
          {"ask", "-ask", "Asking", "/decision-h-31/asks", "Why?"},
          {"send", "-send", "Sending", @slug, "Go on"}
        ] do
      view |> element(chat <> "-talk") |> render_hook(event, %{question: went})
      assert_receive {:posted, posted, late}
      assert posted =~ path

      # The page answers meanwhile, and a second tap asks nothing more.
      assert has_element?(view, chat <> button <> "[disabled]", waits)
      refute has_element?(view, chat <> ~s(-talk[data-went="#{went}"]))
      view |> element(chat <> "-talk") |> render_hook(event, %{question: went})
      refute_received {:posted, _path, _pid}

      send(late, {:answer, 200, %{"ask" => %{}, "outcome" => "sent"}})
      render_async(view)
      assert has_element?(view, chat <> ~s(-talk[data-went="#{went}"]))
      refute has_element?(view, chat <> button <> "[disabled]")
    end

    # One that it refuses stays with the owner, and says which machine it means.
    view |> element(chat <> "-talk") |> render_hook("ask", %{question: "And now?"})
    assert_receive {:posted, _path, late}
    words = "This machine has no personal login of Claude or Codex that could answer this."
    send(late, {:answer, 422, %{"error" => words}})
    render_async(view)
    assert has_element?(view, chat <> "-problem", "annex has no personal login")
    refute has_element?(view, chat, "This machine")
    refute has_element?(view, chat <> ~s(-talk[data-went="And now?"]))
  end
end
