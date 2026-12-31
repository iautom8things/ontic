defmodule OnticWeb.LinkedDraftsTest do
  # A draft that waits on another of the owner's machines takes new text on its card here
  # (ontic.attention.linked_draft_edit).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.attention.linked_draft_edit"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.Remote

  @slug "0193a0a0-0000-7000-8000-0000000000c3"
  @card "#act-object-peer-annex--hold-h-31"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  defp hold(revision, body) do
    %{
      "ref" => "h-31",
      "kind" => "draft",
      "target" => "#harbor",
      "revision" => revision,
      "payload" => %{"kind" => "slack_message", "body" => body}
    }
  end

  # The other machine: its draft's versions, and what it hears.
  defp annex!(conn, signoff, more \\ %{}) do
    test = self()
    {:ok, texts} = Agent.start_link(fn -> ["It ships Thursday."] end)

    detail = %{
      "hold" => hold(0, "It ships Thursday."),
      "signoff" =>
        Map.merge(
          %{"facts" => [], "approve" => "Approve", "if_approve" => "", "if_deny" => ""},
          signoff
        )
    }

    item = %{
      "id" => "hold-h-31",
      "kind" => "draft",
      "group" => "sign_off",
      "title" => "Sign off",
      "who" => "Chat",
      "session_id" => "an-ended-session",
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

    item = Map.merge(item, more)
    snapshot = Map.merge(FleetStub.snapshot(), %{"waiting" => [item], "agents" => [agent]})

    FleetStub.online!("annex", snapshot, fn conn ->
      "/peer/v1/operator/approvals/draft/hold-h-31/" <> what = conn.request_path
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      if what == "revise", do: send(test, {:revise, Jason.decode!(body)})
      {status, answer} = answer(what, body, texts)
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)
    end)

    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#act-peer-thread-annex--" <> @slug) |> render_click()
    {view, texts}
  end

  defp answer("revise", body, texts) do
    %{"base" => base, "texts" => %{"body" => text}} = Jason.decode!(body)

    Agent.get_and_update(texts, fn had ->
      if base == length(had) - 1,
        do: {{200, %{"hold" => hold(base + 1, text)}}, had ++ [text]},
        else: {{409, %{"error" => "changed"}}, had}
    end)
  end

  defp answer("versions", _body, texts) do
    texts = Agent.get(texts, & &1)

    versions =
      for {text, n} <- Enum.with_index(texts),
          do: %{
            "n" => n,
            "by" => if(n == 0, do: "agent", else: "owner"),
            "fields" => %{"body" => text}
          }

    {200, %{"hold" => hold(length(texts) - 1, List.last(texts)), "versions" => versions}}
  end

  defp answer("asks/source", _body, _texts),
    do: {200, %{"card" => "{}", "conversation" => nil, "folders" => []}}

  defp answer("asks", _body, _texts), do: {200, %{"asks" => [], "waiting" => true}}

  defp save(view, text) do
    view |> element(@card <> "-text-form") |> render_submit(%{"text" => %{"body" => text}})
    render_async(view)
  end

  test "Edit by hand, Show changes and Undo work over the link", %{conn: conn} do
    {view, _texts} = annex!(conn, %{"edits" => true})
    view |> element(@card <> "-text-edit") |> render_click()
    save(view, "It ships Friday.")

    assert_received {:revise, %{"base" => 0, "texts" => %{"body" => "It ships Friday."}}}
    assert has_element?(view, @card <> "-body", "It ships Friday.")
    # The old text is read from there after the change.
    render_async(view)
    assert has_element?(view, @card <> "-text-version", "Version 2 of 2, changed by you")
    assert has_element?(view, @card <> "-text-diff-body del", "Thursday")

    view |> element(@card <> "-text-undo") |> render_click()
    render_async(view)
    assert_received {:revise, %{"base" => 1, "texts" => %{"body" => "It ships Thursday."}}}
    assert has_element?(view, @card <> "-body", "It ships Thursday.")
  end

  test "a change made there meanwhile is shown before a second Save replaces it", %{conn: conn} do
    {view, texts} = annex!(conn, %{"edits" => true})
    view |> element(@card <> "-text-edit") |> render_click()
    Agent.update(texts, &(&1 ++ ["From the other machine."]))
    save(view, "Mine.")

    assert has_element?(view, @card <> "-text-problem", "The draft changed meanwhile.")
    assert has_element?(view, @card <> "-body", "From the other machine.")
    save(view, "Mine.")
    assert has_element?(view, @card <> "-body", "Mine.")
  end

  @tag spec: "ontic.attention.draft_asks"
  test "a login of this machine changes the text there, where the other has none", %{conn: conn} do
    ToolsHelpers.clean_secrets(%{})
    said = %{reply: "It says Friday now.", changes: %{body: "It ships Friday."}}
    model = fn _pick, _system, _input -> {:ok, %{text: Jason.encode!(said), usage: %{}}} end
    Ontic.TestEnv.put(Ontic.Cards.Asks, runner: model)
    off = "This machine has no work login of Claude or Codex that could answer this."
    more = %{"asks_off" => off, "asks_domain" => "work"}
    {view, _texts} = annex!(conn, %{"edits" => true}, more)

    assert has_element?(view, @card <> "-ask", "Ask")
    view |> element(@card <> "-chat-talk") |> render_hook("ask", %{question: "Make it Friday."})
    assert_receive {:revise, %{"base" => 0, "texts" => %{"body" => "It ships Friday."}}}, 5_000
    eventually(fn -> has_element?(view, @card <> "-chat", "made version 2") end)
  end

  test "a machine that says nothing of changes shows the draft without the buttons", %{conn: conn} do
    {view, _texts} = annex!(conn, %{})
    assert has_element?(view, @card <> "-body", "It ships Thursday.")
    refute has_element?(view, @card <> "-text-edit")
  end
end
