defmodule Ontic.Fleet.SnapshotRestTest do
  # A machine with more to say than its snapshot holds (ontic.access.req.peer_snapshot_rest).
  # Both ends run here: annex's peer process reads this machine's own agent endpoint.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.peer_snapshot_rest"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 1, session!: 2]

  alias Ontic.{Attention, FleetStreamAdapter, FleetStub, Instances, Ledger}
  alias Ontic.Fleet.{Peer, Remote, SnapshotRest, Store}
  alias Ontic.Holds.Hold
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.Peer.{ReadController, SnapshotCache}

  setup do
    FleetStub.use_stub!()
    seeded = seed!()
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    link!(~w(work personal))
    {:ok, session: session!(seeded.pm), project: seeded.triage}
  end

  defp link!(domains) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp endpoint(conn), do: OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))

  # `lost?` says of a path whether its answer is lost on the way.
  defp connect!(lost? \\ fn _path -> false end) do
    FleetStub.peer!("annex")
    test = self()
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())

    Req.Test.stub(Ontic.Req, fn conn ->
      conn = Plug.Conn.put_req_header(conn, "x-ontic-peer", "annex")
      send(test, {:asked, conn.request_path})

      cond do
        lost?.(conn.request_path) ->
          Req.Test.transport_error(conn, :timeout)

        conn.request_path == "/peer/v1/events" ->
          {owner, gen} = conn.private.req_private.ontic_fleet
          endpoint(FleetStreamAdapter.wrap(conn, owner, gen))

        true ->
          endpoint(conn)
      end
    end)

    start_supervised!({Peer, name: "annex", callers: [self()]})
    assert_receive {:fleet_changed, "annex", :snapshot}, 10_000
    Store.get("annex")
  end

  defp pages_asked(found \\ []) do
    receive do
      {:asked, "/peer/v1/snapshot/rest/" <> page} -> pages_asked([page | found])
      {:asked, _other} -> pages_asked(found)
    after
      0 -> Enum.reverse(found)
    end
  end

  defp ask!(session, project, bytes) do
    n = System.unique_integer([:positive]) + 800_000

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "An ask", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :ask,
           target: "May the import run?",
           payload: %{"command" => String.duplicate("c", bytes)},
           status: :pending,
           agent_id: session.agent_id,
           session_id: session.id,
           project_id: project.id
         })}
      end)

    hold
  end

  defp watch!(n) do
    at = DateTime.add(~U[2026-12-30 12:00:00.000000Z], n, :minute)

    Repo.insert!(%Watch{
      repo_slug: "acme/" <> String.duplicate("shop", 20),
      pr_number: n,
      domain: :work,
      target_kind: :thread,
      target_ref: Ecto.UUID.generate(),
      inserted_at: at,
      updated_at: at,
      expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
    })
  end

  defp waiting_there(peer) do
    for row <- Remote.rows([peer]), row.kind == :ask, into: %{}, do: {row.data.remote_id, row}
  end

  test "the other machine shows every card with its buttons and every pull request", c do
    holds = for _ <- 1..3, do: ask!(c.session, c.project, 120_000)
    for n <- 1..30, do: watch!(n)

    peer = connect!()
    assert [_ | _] = peer.snapshot["rest"]
    there = waiting_there(peer)

    for %{ref: ref, payload: payload} <- holds do
      row = there["ask-" <> ref]
      assert %{data: %{blind?: false, digest: "" <> _, hold: %{payload: ^payload}}} = row
      assert "allow_once" in Remote.offered(row)
    end

    assert Enum.sort(for w <- peer.snapshot["pr_watches"], do: w["pr_number"]) ==
             Enum.to_list(1..30)

    assert peer.snapshot["truncated"]["pr_watches"] == 0
    assert Remote.left_out([peer]) == []
  end

  test "a link for work alone gets the pages of its own snapshot", c do
    link!(["work"])
    holds = for _ <- 1..3, do: ask!(c.session, c.project, 120_000)
    peer = connect!()
    assert [_ | _] = peer.snapshot["rest"]
    there = waiting_there(peer)
    for hold <- holds, do: assert("allow_once" in Remote.offered(there["ask-" <> hold.ref]))
  end

  test "a page that is here is not read again, and a new row brings one new page", c do
    for _ <- 1..3, do: ask!(c.session, c.project, 120_000)
    for n <- 1..30, do: watch!(n)
    %{snapshot: %{"rest" => named}} = connect!()
    assert Enum.sort(pages_asked()) == Enum.sort(named)

    watch!(31)
    Attention.broadcast()
    assert_receive {:fleet_changed, "annex", :snapshot}, 10_000
    peer = Store.get("annex")
    assert length(peer.snapshot["pr_watches"]) == 31
    assert [_only_one] = pages_asked()
  end

  test "a page that is lost is asked for again, and takes away nothing that was shown", c do
    for _ <- 1..3, do: ask!(c.session, c.project, 120_000)
    for n <- 1..30, do: watch!(n)
    lost = :atomics.new(1, [])
    :atomics.put(lost, 1, 1)
    peer = connect!(fn path -> path =~ "/rest/" and :atomics.get(lost, 1) == 1 end)
    assert peer.status == :online
    assert peer.snapshot["truncated"]["pr_watches"] == 30
    blind = for {_ref, row} <- waiting_there(peer), row.data.blind?, do: row
    assert blind != []

    :atomics.put(lost, 1, 0)
    Attention.broadcast()
    assert_receive {:fleet_changed, "annex", :snapshot}, 10_000
    peer = Store.get("annex")
    assert peer.snapshot["truncated"]["pr_watches"] == 0
    refute Enum.any?(waiting_there(peer), fn {_ref, row} -> row.data.blind? end)

    :atomics.put(lost, 1, 1)
    for n <- 31..32, do: watch!(n)
    Repo.update_all(Watch, set: [events: 7])
    Attention.broadcast()
    assert_receive {:fleet_changed, "annex", :snapshot}, 10_000
    peer = Store.get("annex")
    assert length(peer.snapshot["pr_watches"]) == 30
    assert peer.snapshot["truncated"]["pr_watches"] == 2
    refute Enum.any?(waiting_there(peer), fn {_ref, row} -> row.data.blind? end)

    # The pages say so only when the next read lacks them too.
    assert Remote.left_out([peer]) == []
    watch!(33)
    Attention.broadcast()
    assert_receive {:fleet_changed, "annex", :snapshot}, 10_000

    assert [%{counts: %{"pr_watches" => 3}, outdated?: false}] =
             Remote.left_out([Store.get("annex")])
  end

  test "a change between the snapshot and its first page takes nothing away", c do
    name = :"snapshots-#{System.unique_integer([:positive])}"
    Ontic.TestEnv.put(SnapshotCache, name: name)
    start_supervised!({SnapshotCache, name: name, callers: [self()]})
    holds = for _ <- 1..3, do: ask!(c.session, c.project, 120_000)
    for n <- 1..30, do: watch!(n)
    test = self()
    moved = :atomics.new(1, [])

    # Everything moves as the first page is asked for: no page of now has the name it had.
    peer =
      connect!(fn path ->
        if path =~ "/rest/" and :atomics.exchange(moved, 1, 1) == 0 do
          Repo.update_all(Watch, set: [events: 7, updated_at: DateTime.utc_now()])

          {:ok, _} =
            Ledger.transact({:system, :test}, "The asks change", fn _change ->
              {3, _} = Repo.update_all(Hold, set: [target: "May it run now?"])
              {:ok, nil}
            end)

          Attention.broadcast()
          send(test, :moved)
        end

        false
      end)

    assert_received :moved
    assert peer.snapshot["truncated"]["pr_watches"] == 0
    assert length(peer.snapshot["pr_watches"]) == 30
    there = waiting_there(peer)
    for hold <- holds, do: assert("allow_once" in Remote.offered(there["ask-" <> hold.ref]))
  end

  defp worker!(session, n, at) do
    ref = "shop-#{n}"
    done = %{kind: :worker, ticket_ref: ref, status: :ended, started_at: at, ended_at: at}
    id = session!(Ontic.Agents.get(session.agent_id), done).id

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok,
         Repo.insert!(%Ontic.Workers.Worker{
           ticket_ref: ref,
           title: "Worker #{n}",
           domain: :work,
           repo: "acme/shop",
           status: :started,
           session_id: id,
           session_ids: [id],
           started_at: at,
           stopped_at: at
         })}
      end)

    ref
  end

  defp ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)

  # What one read brings, before its pages are in it.
  defp sent(params) do
    {:ok, req} = Peer.rpc("annex")
    {:ok, %{status: 200, body: body}} = Req.get(req, url: "/peer/v1/snapshot", params: params)
    if is_binary(body), do: Jason.decode!(body), else: body
  end

  test "what ended over a day ago, or before the last 20, crosses once in pages", c do
    # 22 of the last day and 3 older ones, and the same with pull requests.
    hours = Enum.to_list(1..22) ++ [30, 40, 50]
    for h <- hours, do: worker!(c.session, h, ago(h))

    for h <- hours do
      watch = watch!(h)
      Repo.update!(Ecto.Changeset.change(watch, status: :merged, state_changed_at: ago(h)))
    end

    watch!(100)
    peer = connect!()
    refs = for h <- hours, do: "shop-#{h}"
    assert Enum.sort(for w <- Remote.workers([peer]), do: w.ref) == Enum.sort(refs)
    assert length(peer.snapshot["pr_watches"]) == 26
    assert Remote.left_out([peer]) == []
    assert [_workers, _watches] = pages_asked()

    snapshot = sent(%{"older" => "1"})
    assert for(w <- snapshot["workers"], do: w["ref"]) == Enum.take(refs, 20)
    assert length(snapshot["pr_watches"]) == 21
    assert %{"workers" => 5, "pr_watches" => 5} = snapshot["truncated"]

    # An older Ontic does not ask for that and still gets all of them.
    assert %{"workers" => all, "truncated" => %{"workers" => 0}} = whole = sent(%{})
    assert length(all) == 25
    refute Map.has_key?(whole, "rest")

    watch!(101)
    Attention.broadcast()
    assert_receive {:fleet_changed, "annex", :snapshot}, 10_000
    assert length(Store.get("annex").snapshot["pr_watches"]) == 27
    assert pages_asked() == []
  end

  test "few that ended long ago are all older ones", c do
    for h <- [2, 30], do: worker!(c.session, h, ago(h))
    connect!()
    assert %{"workers" => [%{"ref" => "shop-2"}]} = sent(%{"older" => "1"})
  end

  @tag spec: "ontic.access.req.peer_snapshot_reads"
  test "a worker that finished while its starter's machine was away for days is still told", c do
    ref = worker!(c.session, 72, ago(72))
    for h <- 1..21, do: worker!(c.session, h, ago(h))
    {:ok, watch} = Ontic.Fleet.RemoteNotify.register("annex", ref, c.session, "running")
    connect!()
    refute ref in for(w <- sent(%{"older" => "1"})["workers"], do: w["ref"])
    assert %{status: :notified} = Repo.reload!(watch)
  end

  test "a link for one domain gets no page of the other one", c do
    for _ <- 1..3, do: ask!(c.session, c.project, 120_000)
    %{snapshot: %{"rest" => [page | _]}} = connect!()

    key = File.read!(Peer.key_path("annex"))

    read = fn page ->
      %{Phoenix.ConnTest.build_conn() | host: "127.0.0.1"}
      |> Plug.Conn.put_req_header("x-ontic-peer", "annex")
      |> Plug.Conn.put_req_header("authorization", "Bearer #{key}")
      |> Phoenix.ConnTest.dispatch(
        OnticWeb.AgentEndpoint,
        :get,
        "/peer/v1/snapshot/rest/" <> page,
        %{"shared" => "1"}
      )
    end

    assert read.(page).status == 200
    assert read.("no-such-page").status == 404
    link!(["personal"])
    assert %{status: 404, resp_body: body} = read.(page)
    refute body =~ "cccc"
  end

  test "rows come back in their order, however many pages they take" do
    row = &%{"key" => "chat:#{&1}", "pad" => String.duplicate("p", 9_000)}
    step = %{"id" => "f1", "steps" => [%{"title" => "s"}]}

    snapshot = %{
      "waiting" => [],
      "agents" => for(n <- 1..100, do: row.(n)),
      "workers" => [],
      "flows" => [step],
      "pr_watches" => [],
      "truncated" => %{"workers" => 0, "agents" => 0, "pr_watches" => 0, "flows" => 0}
    }

    {cut, left} = ReadController.split(snapshot, Peer.snapshot_max())
    assert cut["truncated"]["agents"] > 60
    pages = for {_name, json} <- SnapshotRest.pages(left), do: Jason.decode!(json)
    assert length(pages) > 3
    assert SnapshotRest.put(cut, pages) == snapshot

    # An Ontic from after this one may name a list that is not known here.
    assert SnapshotRest.put(cut, [%{"list" => "later", "rows" => [%{}]}]) == cut
    assert SnapshotRest.named(cut) == []
  end
end
