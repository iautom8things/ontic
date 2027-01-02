defmodule OnticWeb.RemoteMessagesLiveTest do
  # Messages between agents on two of the owner's machines as the thread and
  # the session reader draw them: this machine is homebox, the other annex.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 1]

  alias Ontic.{FakeHarness, FleetStub, Instances, Messages, Repo, Runtime, Tools, ToolsHelpers}
  alias Ontic.Fleet.Outbox
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Context

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    FleetStub.use_stub!()
    ToolsHelpers.put_env(Ontic.Instances.Config, name: "homebox")
    File.mkdir_p!(Path.dirname(Instances.peers_path()))

    File.write!(
      Instances.peers_path(),
      Jason.encode!([
        %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
      ])
    )

    File.chmod!(Instances.peers_path(), 0o600)
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded, log: fake.log}
  end

  defp start!(agent) do
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    id
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    assert eventually(fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end)
    view
  end

  defp wait_for(view, selector, text),
    do: assert(eventually(fn -> has_element?(view, selector, text) end))

  defp from_annex(them, text) do
    {:ok, _} =
      Messages.receive_remote(%{
        instance: "annex",
        domain: :work,
        message_id: "msg-" <> Ecto.UUID.generate(version: 7),
        to: "triage-pm",
        text: text,
        via: "messages.send",
        sender_session_id: them,
        sender_name: "Env PM"
      })
  end

  @tag spec: "ontic.web.threads.req.remote_messages"
  test "remote messages render received folds and sent outbox states across live, reload, and reader",
       %{conn: conn, s: s, log: log} do
    receiver = start!(s.pm)
    them = Ecto.UUID.generate(version: 7)
    view = page(conn, ~p"/chat/triage-pm")

    from_annex(them, "Is the poller green?")
    await_event(receiver, {:turn_done, _})
    wait_for(view, "[data-sender=peer] summary", "Env PM")
    assert has_element?(view, "[data-sender=peer] summary [data-instance=annex]", "annex")
    assert has_element?(view, "[data-sender=peer] summary [data-mark=remote]")
    refute has_element?(view, "[data-sender=peer] summary [data-mark=unknown]")

    assert has_element?(
             view,
             ~s([data-sender=peer] + a[href="/instances/annex/sessions/#{them}"][aria-label="Open thread: Env PM on annex"])
           )

    assert has_element?(view, "[data-row=traffic] > [data-sender=peer] [data-name=rest]")

    from_annex(them, "/compact")
    await_event(receiver, {:turn_done, _})
    wait_for(view, "[data-sender=peer] summary code", "/compact")

    ctx = Session |> Repo.get!(receiver) |> Context.for_session()

    sends =
      for to <- ["env-pm", "triage-pm", "ops-pm"] do
        {:ok, answer} =
          Tools.call(ctx, "messages_send", %{"to" => "annex/" <> to, "text" => "Hi"})

        answer
      end

    [delivered, _waiting, expired] =
      for %{message_id: id} <- sends, do: Repo.get_by!(Outbox, message_id: id)

    there = Ecto.UUID.generate(version: 7)
    Outbox.delivered!(delivered, there, "Env PM")
    expired |> Ecto.Changeset.change(status: :expired, body: nil) |> Repo.update!()

    tools =
      for {answer, id} <- Enum.zip(sends, ["one", "two", "three"]) do
        %{
          call_id: id,
          name: "mcp__ontic__messages_send",
          input: %{},
          output: Jason.encode!(answer)
        }
      end

    completed_at = DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

    received_history =
      for {prompt, i} <-
            Enum.with_index(
              Enum.filter(FakeHarness.prompts(log), &(&1["session"] == receiver)),
              1
            ) do
        turn = Repo.get_by!(Turn, session_id: receiver, seq: i)

        %{
          message_id: "provider-#{i}",
          role: :user,
          text: prompt["text"],
          at: turn.started_at |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601(),
          tools: []
        }
      end

    history =
      received_history ++
        [%{role: :assistant, message_id: "results", text: "", at: completed_at, tools: tools}]

    FakeHarness.put_env(FakeHarness, history: history)
    reloaded = page(conn, ~p"/chat/triage-pm")
    render_async(reloaded, 5_000)

    assert has_element?(reloaded, "details[data-sender=peer] summary", "Env PM")
    assert has_element?(reloaded, "details[data-sender=peer] summary [data-instance=annex]")
    assert has_element?(reloaded, "details[data-sender=peer] summary code", "/compact")
    refute render(reloaded) =~ "Unknown agent"

    refute has_element?(reloaded, "#sent-one a")
    refute has_element?(reloaded, "#sent-one [data-read]")
    reloaded |> element("#sent-one button[phx-click=toggle]") |> render_click()

    assert has_element?(
             reloaded,
             ~s(#sent-one[data-instance=annex] a[href="/instances/annex/sessions/#{there}"][title="Open thread: Env PM on annex"])
           )

    assert has_element?(
             reloaded,
             "[data-chips] #sent-one .o-sent-chip [data-name=rest]",
             "Env PM"
           )

    refute has_element?(reloaded, "#sent-one .sr-only", "ead")
    refute has_element?(reloaded, "[data-chips] #sent-two, [data-chips] #sent-three")

    assert has_element?(reloaded, "#sent-one [data-mark=remote]")
    assert has_element?(reloaded, "#sent-two[data-outbox=queued]", "Queued for")

    assert has_element?(
             reloaded,
             "#sent-two [data-lamp=quiet][data-state=queued]",
             "Sends when online"
           )

    refute has_element?(reloaded, "a#sent-two")
    assert has_element?(reloaded, "#sent-three[data-outbox=failed]", "Not delivered to")

    assert has_element?(
             reloaded,
             "#sent-three [data-lamp=stuck][data-state=failed]",
             "Offline 24h"
           )

    assert has_element?(reloaded, "#sent-three-diagnose", "Ask Operator")
    refute has_element?(reloaded, "[id$=-evidence]")

    reader = page(conn, ~p"/sessions/#{receiver}")
    render_async(reader)
    assert has_element?(reader, "#t-1 b", "Env PM")
    assert has_element?(reader, "#t-1 [data-instance=annex]", "annex")
    assert has_element?(reader, "#t-1 p.text-body", "Is the poller green?")
    assert has_element?(reader, "#t-2 p.font-mono", "/compact")
    refute render(reader) =~ "Unknown agent"
  end
end
