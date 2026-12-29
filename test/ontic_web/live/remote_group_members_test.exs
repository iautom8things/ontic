defmodule OnticWeb.RemoteGroupMembersTest do
  # A thread group holding threads on two machines (TG2): the rail and
  # /threads draw the other machine's members from its last snapshot,
  # online, offline and cut, under the domain focus, with one lit row.
  # Each test's fleet and topic are its own.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ThreadGroups}
  alias Ontic.Fleet.{Peer, Store}
  alias OnticWeb.DomainFocus

  setup [:register_and_log_in_owner, :rail_by_attention]

  setup do
    FleetStub.use_stub!()

    {:ok, group} =
      ThreadGroups.create("Release train", [
        {:peer, "annex", "chat:a-1"},
        {:peer, "annex", "thread:t-2"},
        {:peer, "annex", "thread:cut"}
      ])

    %{group: group}
  end

  # annex as this machine last read it: the Triage PM (work), a
  # personal project thread idle, and no row for thread:cut.
  defp annex!(status, presence \\ "working") do
    FleetStub.peer!("annex", %{
      status: status,
      allowed_domains: [:work, :personal],
      last_seen_at: ~U[2026-12-09 08:00:00Z],
      snapshot: %{
        "instance" => "annex",
        "waiting" => [],
        "agents" => [
          %{
            "key" => "chat:a-1",
            "domain" => "work",
            "slug" => "triage-pm",
            "name" => "Triage PM",
            "presence" => presence,
            "harness" => "claude",
            "mark" => %{"shape" => 2, "hue" => 3}
          },
          %{
            "key" => "thread:t-2",
            "domain" => "personal",
            "slug" => "t-2",
            "name" => "Garden plan",
            "presence" => "idle",
            "harness" => "codex",
            "mark" => %{"shape" => 4, "hue" => 1}
          }
        ],
        "workers" => [],
        "truncated" => %{"workers" => 0, "agents" => 1},
        "capabilities" => %{}
      }
    })
  end

  defp member(group, key), do: "#thread-group-#{group.id} #peer-thread-annex--#{key}"

  defp duplicate_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[id]")
    |> LazyHTML.attribute("id")
    |> Enum.frequencies()
    |> Enum.filter(fn {_id, n} -> n > 1 end)
  end

  @tag spec: ["ontic.web.shell.req.remote_group_members", "ontic.thread_groups.remote_members"]
  test "an online machine's members draw with its tag, omit cut rows, and obey domain focus",
       %{conn: conn, group: group} do
    annex!(:online)
    {:ok, view, _html} = live(conn, "/workers")

    assert has_element?(view, "#rail-quiet " <> member(group, "triage-pm"))
    assert has_element?(view, member(group, "triage-pm") <> " [data-instance=annex]")

    assert has_element?(
             view,
             member(group, "triage-pm") <> "[href='/instances/annex/chat/triage-pm']"
           )

    assert has_element?(view, member(group, "t-2"))
    refute has_element?(view, member(group, "t-2") <> " [data-offline]")
    refute has_element?(view, "#peer-thread-annex--cut")
    assert has_element?(view, "#thread-group-#{group.id}-count", "2")
    assert duplicate_ids(view) == []

    {:ok, threads, _html} = live(conn, "/threads")
    render_async(threads)
    assert has_element?(threads, "#threads-quiet " <> member(group, "triage-pm"))
    assert has_element?(threads, member(group, "t-2"))
    assert duplicate_ids(threads) == []

    DomainFocus.set(:work)
    {:ok, work, _html} = live(conn, "/workers")
    render_async(work)

    # The focus leaves one member, which draws as its own row with no heading.
    refute has_element?(work, "#thread-group-#{group.id}")
    assert has_element?(work, "#rail-quiet #peer-thread-annex--triage-pm")
    refute has_element?(work, "#peer-thread-annex--t-2")

    DomainFocus.set(:personal)
    {:ok, personal, _html} = live(conn, "/threads")
    render_async(personal)
    refute has_element?(personal, "#peer-thread-annex--triage-pm")
    assert has_element?(personal, "#threads-quiet #peer-thread-annex--t-2")
  end

  @tag spec: [
         "ontic.web.shell.req.remote_group_members",
         "ontic.web.shell.req.keep_in_place",
         "ontic.web.shell.req.rail_days"
       ]
  test "a peer group keeps its day while its members start and finish work", %{
    conn: conn,
    group: group
  } do
    conn = put_req_cookie(conn, OnticWeb.Plugs.RailModeCookie.cookie(), "fixed")

    for {path, list} <- [{"/workers", "#rail"}, {"/threads", "#threads"}] do
      annex!(:online, "idle")
      {:ok, before_work, _html} = live(conn, path)
      render_async(before_work)
      row = member(group, "triage-pm")
      earlier = list <> "-earlier " <> row
      assert has_element?(before_work, earlier <> "[data-presence=idle]")

      publish_presence!("working")

      assert eventually(fn ->
               has_element?(before_work, earlier <> " [data-word]:not(.sr-only)", "Working")
             end)

      {:ok, during_work, _html} = live(conn, path)
      render_async(during_work)
      assert has_element?(during_work, earlier <> "[data-presence=working]")

      publish_presence!("idle")
      assert eventually(fn -> has_element?(during_work, earlier <> "[data-presence=idle]") end)
      assert eventually(fn -> has_element?(before_work, earlier <> "[data-presence=idle]") end)

      {:ok, after_work, _html} = live(conn, path)
      render_async(after_work)
      assert has_element?(after_work, earlier <> "[data-presence=idle]")
    end
  end

  defp publish_presence!(presence) do
    Store.update("annex", fn peer ->
      %{peer | snapshot: put_in(peer.snapshot, ["agents", Access.at(0), "presence"], presence)}
    end)

    Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, "annex", :snapshot})
  end

  @tag spec: "ontic.web.shell.req.remote_group_members"
  test "fleet status updates redraw members offline live and opening an offline member lights it as current",
       %{conn: conn, group: group} do
    annex!(:online)
    {:ok, workers, _html} = live(conn, "/workers")
    assert has_element?(workers, "#rail-quiet " <> member(group, "triage-pm"))

    Store.update("annex", &%{&1 | status: :offline})
    Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, "annex", :status})

    assert eventually(fn ->
             has_element?(
               workers,
               "#rail-quiet " <> member(group, "triage-pm") <> "[data-presence=off]"
             )
           end)

    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")

    assert has_element?(
             view,
             "#rail-quiet " <> member(group, "triage-pm") <> "[data-presence=off]"
           )

    assert has_element?(view, member(group, "triage-pm") <> "[aria-current=page]")
    refute has_element?(view, "#rail [aria-current=page]:not(#peer-thread-annex--triage-pm)")
    assert has_element?(view, member(group, "cut"), "Project thread")
    assert has_element?(view, member(group, "cut") <> " [data-instance=annex]")
    assert duplicate_ids(view) == []
  end

  @tag spec: "ontic.web.shell.req.remote_group_members"
  test "chats no snapshot names each keep a row while their machine is away" do
    peers = [%{name: "annex", status: :offline, enabled: true, allowed_domains: [:work]}]
    members = for id <- ~w(a b), do: %{peer: "annex", peer_key: "chat:" <> id, group_id: "g"}
    rows = OnticWeb.RailPeers.peer_members(members, [], peers)
    assert rows |> Enum.uniq_by(&{&1.slug, &1.id}) |> length() == 2
  end

  defp eventually(fun), do: Ontic.RuntimeCase.eventually(fun, 2_000)
end
