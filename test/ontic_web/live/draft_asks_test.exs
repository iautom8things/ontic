defmodule OnticWeb.DraftAsksTest do
  # Changing a draft by asking on its card, here and on a linked machine.
  # async: false -- opens holds, whose numbers two tests at once wait for on Postgres
  use OnticWeb.ConnCase, async: false

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Holds, Ledger, Repo, TestEnv}
  alias Ontic.Cards.Asks
  alias Ontic.Fleet.Remote
  alias Ontic.Holds.{Draft, Hold}

  @moduletag :attention
  @moduletag spec: "ontic.attention.draft_asks"

  @slug "0193a0a0-0000-7000-8000-0000000000c3"
  @field "Ask about this, or say what to change"

  setup :register_and_log_in_owner

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    {:ok, session: session!(seed!().pm, %{turn: 2})}
  end

  defp draft!(session) do
    n = System.unique_integer([:positive]) + 900_000

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A draft", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :draft,
           backend: "local",
           status: Hold.initial_status("local"),
           tool: "slack_post_message",
           target: "#harbor",
           payload: %{"kind" => "slack_message", "to" => "C1", "body" => "It ships Thursday."},
           agent_id: session.agent_id,
           session_id: session.id,
           project_id: session.project_id
         })}
      end)

    hold
  end

  # Answers once the test says so, with text for the draft.
  defp model(text) do
    test = self()

    TestEnv.put(Asks,
      runner: fn _pick, _system, _input ->
        send(test, {:asked, self()})
        receive(do: (:go -> :ok))
        answer = %{reply: "Here it is.", changes: %{body: text}}
        {:ok, %{text: Jason.encode!(answer), usage: %{}}}
      end
    )
  end

  defp dialog(conn, hold) do
    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#act-thread-row-triage-pm") |> render_click()
    {view, "#act-signoff-" <> hold.ref}
  end

  defp ask(view, card),
    do:
      view |> element(card <> "-chat-talk") |> render_hook("ask", %{question: "Friday, please."})

  test "one field asks and changes, and the version waits for Approve", c do
    hold = draft!(c.session)
    {view, card} = dialog(c.conn, hold)

    # The field stands with the buttons it switches, and the questions have none of their own.
    assert has_element?(view, ~s(#{card} [data-own-words] textarea[placeholder="#{@field}"]))
    assert has_element?(view, "#{card} [data-own-words] [data-with-words] [data-ask]", "Ask")
    refute has_element?(view, "#{card}-chat textarea")
    # Both bands stand side by side in one box, for the panel and the browser's hook.
    assert has_element?(view, "#{card} [data-card-chat] ~ [data-card-foot]")

    model("It ships Friday.")
    ask(view, card)
    assert has_element?(view, card <> ~s(-chat-talk[data-went="Friday, please."]))
    assert has_element?(view, card <> "-chat[data-thinking]")
    assert_receive {:asked, runs}
    send(runs, :go)

    eventually(fn -> has_element?(view, card <> "-chat-ask-1", "made version 2") end)

    eventually(fn ->
      render_async(view)
      has_element?(view, card <> "-text-version", "Version 2 of 2, changed as you asked")
    end)

    assert has_element?(view, card <> "-body", "It ships Friday.")
    assert has_element?(view, card <> "-text-diff-body del", "Thursday")
    refute has_element?(view, card <> "-chat-ask-1-use")
    assert Holds.get(hold.ref).status == :pending
  end

  test "a text that came after a change by hand waits for one tap, and Undo takes it back", c do
    hold = draft!(c.session)
    {view, card} = dialog(c.conn, hold)
    model("It ships Friday.")
    ask(view, card)
    assert_receive {:asked, runs}
    {:ok, _} = Draft.revise(hold.ref, "ontic-user", 0, %{"body" => "By hand."})
    Ontic.Attention.broadcast()
    send(runs, :go)

    use_it = card <> "-chat-ask-1-use"
    eventually(fn -> has_element?(view, use_it, "Use this text") end)

    assert has_element?(
             view,
             card <> "-chat-ask-1-suggested",
             "The draft changed after you asked"
           )

    assert has_element?(view, card <> "-chat-ask-1-suggested", "It ships Friday.")
    eventually(fn -> has_element?(view, card <> "-body", "By hand.") end)
    assert Holds.get(hold.ref).payload["body"] == "By hand."

    eventually(fn -> has_element?(view, use_it <> ~s([phx-value-revision="1"])) end)
    view |> element(use_it) |> render_click()
    render_async(view)

    eventually(fn ->
      render_async(view)
      has_element?(view, card <> "-body", "It ships Friday.")
    end)

    assert %{revision: 2, status: :pending} = Holds.get(hold.ref)
    refute has_element?(view, use_it)

    view |> element(card <> "-text-undo") |> render_click()
    render_async(view)
    assert has_element?(view, card <> "-body", "By hand.")
  end

  test "Use this text over a version they have not seen saves nothing", c do
    hold = draft!(c.session)
    {view, card} = dialog(c.conn, hold)
    model("It ships Friday.")
    ask(view, card)
    assert_receive {:asked, runs}
    {:ok, _} = Draft.revise(hold.ref, "ontic-user", 0, %{"body" => "By hand."})
    send(runs, :go)
    Ontic.Attention.broadcast()
    use_it = card <> "-chat-ask-1-use"
    eventually(fn -> has_element?(view, use_it <> ~s([phx-value-revision="1"])) end)

    # A tap from before the page drew the text by hand.
    view |> element(use_it) |> render_click(%{"revision" => "0"})
    render_async(view)
    assert has_element?(view, card <> "-chat-problem", "The draft changed meanwhile.")
    assert Holds.get(hold.ref).payload["body"] == "By hand."
  end

  describe "a linked machine" do
    setup do
      FleetStub.use_stub!(thread_backoff: [20])
      :ok
    end

    defp annex!(conn, capabilities) do
      test = self()

      hold = %{
        "ref" => "h-31",
        "kind" => "draft",
        "target" => "#harbor",
        "revision" => 0,
        "payload" => %{"kind" => "slack_message", "body" => "It ships Thursday."}
      }

      signoff = %{
        "facts" => [],
        "approve" => "Approve",
        "if_approve" => "",
        "if_deny" => "",
        "edits" => true
      }

      detail = %{"hold" => hold, "signoff" => signoff}

      item = %{
        "id" => "hold-h-31",
        "kind" => "draft",
        "group" => "sign_off",
        "title" => "Sign off",
        "who" => "Plan",
        "session_id" => "s",
        "thread" => @slug,
        "detail" => detail,
        "digest" => Remote.digest(detail)
      }

      agent = %{
        "slug" => @slug,
        "name" => "Plan",
        "session_id" => "s",
        "presence" => "idle",
        "open" => true
      }

      snapshot =
        FleetStub.snapshot()
        |> Map.merge(%{"waiting" => [item], "agents" => [agent]})
        |> Map.update("capabilities", capabilities, &Map.merge(&1, capabilities))

      # It was asked there before, and the draft had changed by then.
      asked = %{
        "id" => Ecto.UUID.generate(),
        "n" => 1,
        "question" => "Friday, please.",
        "reply" => "Here it is.",
        "status" => "done",
        "harness" => "claude",
        "changes" => %{"body" => "It ships Friday."},
        "revision" => nil
      }

      FleetStub.online!("annex", snapshot, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        if conn.method == "POST",
          do: send(test, {:posted, conn.request_path, Jason.decode!(body)})

        revised = %{
          hold
          | "revision" => 1,
            "payload" => %{hold["payload"] | "body" => "It ships Friday."}
        }

        Req.Test.json(conn, %{"asks" => [asked], "waiting" => true, "hold" => revised})
      end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      view |> element("#act-peer-thread-annex--" <> @slug) |> render_click()
      render_async(view)
      {view, "#act-object-peer-annex--hold-h-31"}
    end

    test "keeps the suggested text, and the tap saves it over there", c do
      {view, card} = annex!(c.conn, %{"card_asks" => true, "draft_asks" => true})
      assert has_element?(view, ~s(#{card} textarea[placeholder="#{@field}"]))
      view |> element(card <> "-chat-ask-1-use", "Use this text") |> render_click()
      render_async(view)

      assert_received {:posted, "/peer/v1/operator/approvals/draft/hold-h-31/revise",
                       %{"base" => 0, "texts" => %{"body" => "It ships Friday."}}}
    end

    test "on an older Ontic is asked, and offers no change", c do
      {view, card} = annex!(c.conn, %{"card_asks" => true})
      refute has_element?(view, ~s(#{card} textarea[placeholder="#{@field}"]))
      assert has_element?(view, "#{card} [data-ask]", "Ask")
      refute has_element?(view, card <> "-chat-ask-1-use")
    end

    test "that takes no questions keeps the note alone", c do
      {view, card} = annex!(c.conn, %{})
      assert has_element?(view, ~s(#{card} textarea[placeholder="Add a note"]))
      refute has_element?(view, "#{card} [data-ask]")
    end
  end
end
