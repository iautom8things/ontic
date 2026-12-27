defmodule OnticWeb.ThreadSwarmTest do
  # A swarm on the page of the thread that coordinates it (ontic.web.threads) and in the
  # sidebar (ontic.web.shell), on the fake harness.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{Agents, FakeHarness, Repo, Runtime, ToolsHelpers}
  alias Ontic.Swarms.{Member, Post, Swarm}
  alias Ontic.Workers.Worker

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    swarm = Repo.insert!(%Swarm{goal: "prices in francs", domain: :work})

    Repo.insert!(%Member{
      swarm_id: swarm.id,
      handle: "lead",
      role: :coordinator,
      target_type: :agent,
      target_id: seeded.pm.id
    })

    %{s: seeded, swarm: swarm}
  end

  # A worker of the swarm, with a session that stands at `status`.
  defp member!(%{s: s, swarm: swarm}, handle, status, starter \\ nil) do
    ref = "pay-" <> handle

    session =
      ToolsHelpers.session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: ref,
        project_id: s.triage.id,
        status: status
      })

    {:ok, _change} =
      Ontic.Ledger.transact(:owner, "Add a member's worker", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           board: "/tmp/b",
           repo: "/tmp/b",
           title: "Work of " <> handle,
           project_id: s.triage.id,
           status: :started,
           started_by_agent_id: s.pm.id,
           started_by_session_id: starter,
           session_id: session.id,
           session_ids: [session.id]
         })}
      end)

    Repo.insert!(%Member{
      swarm_id: swarm.id,
      handle: handle,
      role: :author,
      target_type: :worker,
      target_id: ref
    })
  end

  defp start_call(view, pm, swarm) do
    file = Path.join(Ontic.TestTmp.dir!("swarm-replay"), "swarm.jsonl")

    events = [
      %{event: "tool_started", call_id: "c-swarm", name: "mcp__ontic__swarm.start", input: %{}},
      %{
        event: "tool_updated",
        call_id: "c-swarm",
        status: "completed",
        output: Jason.encode!(%{swarm: swarm.id, members: []})
      }
    ]

    File.write!(file, Enum.map_join(events, "\n", &Jason.encode!/1))
    :ok = Runtime.send_message(pm, "m-swarm", "!replay #{file}\n!hang")
    assert eventually(fn -> has_element?(view, "#swarm-" <> swarm.id) end, 5_000)
  end

  @tag spec: ["ontic.web.threads.req.swarm_card", "ontic.web.shell.req.swarm_rows"]
  test "the card stands where the swarm began, follows its board and lists the rest on a click",
       %{conn: conn, s: s, swarm: swarm} = context do
    {:ok, pm} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(pm))
    await_event(pm, {:session_started, _})
    member!(context, "rates", :running, pm)
    for n <- 1..5, do: member!(context, "idle#{n}", :idle, pm)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    refute has_element?(view, "[data-entry=swarm]")

    start_call(view, pm, swarm)
    card = "#swarm-" <> swarm.id
    assert has_element?(view, card, "Swarm on prices in francs")
    assert has_element?(view, "#{card}-rates a[href='/chat/pay-rates']", "Work of rates")
    assert has_element?(view, "#{card}-rates [data-lamp=live]", "Working")
    refute has_element?(view, "#{card}-idle5")
    refute has_element?(view, "#{card}-newest")

    view |> element("#{card}-more", "1 more") |> render_click()
    assert has_element?(view, "#{card}-idle5")
    refute has_element?(view, "#{card}-more")

    # A post shows at once, and what was unfolded stays so.
    author = Repo.get_by!(Member, swarm_id: swarm.id, handle: "rates")

    Repo.insert!(%Post{
      swarm_id: swarm.id,
      n: 1,
      by: :member,
      member_id: author.id,
      text: "At six."
    })

    Phoenix.PubSub.broadcast(Ontic.PubSub, "swarm:" <> swarm.id, {:swarm_changed, swarm.id})
    assert has_element?(view, "#{card}-newest", "At six.")
    assert has_element?(view, "#{card}-idle5")

    # The sidebar names each member by its handle, and no post asks for the owner.
    row = "#thread-row-pay-rates"
    view |> element("#tree-fold-thread-row-triage-pm") |> render_click()
    assert has_element?(view, "#{row} [data-name]", "@rates Work of rates")
    refute has_element?(view, "#rail-needs-you #{row}")

    render_click(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    assert has_element?(view, "#insp-swarm-#{swarm.id}", "1 working, 5 idle")
  end

  @tag spec: "ontic.web.threads.req.swarm_card"
  test "Activity shows the swarm of a thread whose card is out of sight, and none without one",
       %{conn: conn, swarm: swarm} = context do
    member!(context, "rates", :running)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    render_click(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    assert has_element?(view, "#insp-swarm-" <> swarm.id, "Prices in francs")

    {:ok, view, _html} = live(conn, ~p"/chat/chief-of-staff")
    render_async(view, 5_000)
    render_click(view, "inspect_tab", %{"tab" => "work"})
    render_async(view, 5_000)
    refute has_element?(view, "#inspector-swarm")
  end
end
