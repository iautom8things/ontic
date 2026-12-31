Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Tools.UnnamedStartTest do
  # workers.start with no machine named, while a linked one could take the work.
  # The linked machines answer through Req.Test.
  use Ontic.RuntimeCase, async: true

  import Ontic.WorkersHelpers

  @moduletag :tools
  @moduletag spec: "ontic.workers.scheduler"

  alias Ontic.{FleetStub, Instances, Repo, ToolsHelpers, Workers}
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Ops.Capacity.Speed
  alias Ontic.Tools.Workers, as: Tool

  @brief %{"prompt" => "Fix the upload.", "repo" => "octocat/api"}

  setup %{seeded: s} do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2 bw-5t1)]})
    {:ok, board: t.boards["triage"], ctx: s.pm |> ToolsHelpers.session!() |> ToolsHelpers.ctx()}
  end

  # `machines` are {name, free cores}, each online and able to answer a place.
  defp link!(machines, capabilities \\ %{}) do
    machines = for {name, free} <- machines, do: {Atom.to_string(name), free}

    entries =
      for {name, _free} <- machines,
          do: %{"name" => name, "ssh_target" => "me@" <> name, "allowed_domains" => ["work"]}

    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!(entries))
    File.chmod!(Instances.peers_path(), 0o600)

    for {name, free} <- machines do
      FleetStub.write_key!(name, "key-" <> name, :agent_work)
      known = %{"start_ids" => true, "start_places" => true, "worker_cap" => 50}

      capacity = %{
        "cores" => 512,
        "cpu_free" => free / 512,
        "free_cores" => free,
        "speed" => 100.0,
        "speed_test" => Speed.version()
      }

      FleetStub.peer!(name, %{
        status: :online,
        snapshot: %{"capabilities" => Map.merge(known, capabilities), "capacity" => capacity}
      })
    end
  end

  defp full!, do: for(n <- 1..Workers.cap(), do: starting!("adhoc-full-#{n}"))

  defp starting!(ref),
    do: insert_worker!(%{ticket_ref: ref, mode: :prompt, repo: "/tmp/x", status: :starting})

  # `answers` gives each machine's key its answer, a body or :none.
  defp serve(answers) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      ["Bearer key-" <> name] = Plug.Conn.get_req_header(conn, "authorization")
      body = Jason.decode!(body)
      send(test, {:asked, name, body})

      case answers[name] do
        :none -> Req.Test.transport_error(conn, :timeout)
        answer -> Req.Test.json(conn, Map.put(answer, "start_id", body["start_id"]))
      end
    end)
  end

  defp accepted, do: %{"admission" => "accepted", "ticket" => "work-7", "status" => "starting"}

  defp branch!(repo, name, where \\ "heads") do
    refs = Path.join([repo, ".git/refs", where])
    File.mkdir_p!(refs)
    File.write!(Path.join(refs, name), sha())
  end

  defp sha, do: String.duplicate("a", 40)
  defp busy, do: %{"admission" => "busy", "message" => "It is full."}

  test "a start leaves only while this machine is full, and says where and why", %{ctx: ctx} do
    link!(annex: 400)
    serve(%{"annex" => accepted()})
    args = %{"ticket_ref" => "bw-9k1"}

    assert {:ok, %{ticket: "bw-9k1", status: status}} = Tool.call("workers.start", args, ctx)
    assert status in ["starting", "running"]
    refute_received {:asked, _name, _body}

    full!()
    assert {:ok, answer} = Tool.call("workers.start", @brief, ctx)
    assert answer["message"] == "Started on annex, homebox has no free place."
    assert answer["handle"] == "annex/work-7"
    assert_received {:asked, "annex", %{"place" => "auto", "start_id" => _id}}
  end

  test "a machine whose list of workers was cut has as many free places as it says" do
    link!(annex: 400)

    places = fn ->
      [%{places: places}] = Workers.Machines.linked(:work)
      places
    end

    say = fn field, value ->
      Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot[field], value))
    end

    # An older Ontic sends its list alone.
    say.("workers", for(state <- ~w(running idle), do: %{"ref" => state, "state" => state}))
    assert places.() == 49
    say.("active_workers_count", 12)
    assert places.() == 38
  end

  test "a busy machine leaves no row and the next one is asked, and at last this one", %{ctx: ctx} do
    link!(annex: 400, barn: 300)
    full!()

    serve(%{"annex" => busy(), "barn" => accepted()})
    assert {:ok, %{"handle" => "barn/work-7"}} = Tool.call("workers.start", @brief, ctx)
    assert %{peer: "barn"} = Repo.one!(RemoteNotify)

    Repo.delete_all(RemoteNotify)
    serve(%{"annex" => busy(), "barn" => %{busy() | "admission" => "ineligible"}})
    args = %{"ticket_ref" => "bw-9k1"}

    assert {:ok, %{ticket: "bw-9k1", status: "queued"} = answer} =
             Tool.call("workers.start", args, ctx)

    assert answer.message =~ "All #{Workers.cap()} worker slots are busy"
    assert answer.message =~ "annex was asked first and did not take it: It is full."
    assert answer.message =~ "barn was asked first and did not take it: It is full."
    assert Repo.all(RemoteNotify) == []
  end

  test "after a lost answer the repeat goes to that machine under the same id", %{ctx: ctx} do
    link!(annex: 400, barn: 100)
    full!()
    serve(%{"annex" => :none, "barn" => accepted()})

    assert {:error, why} = Tool.call("workers.start", @brief, ctx)
    assert why =~ "annex did not answer, so the work may have started there."
    assert_received {:asked, "annex", %{"start_id" => id}}
    refute_received {:asked, "barn", _body}

    # The choice would fall on barn now, and then on this machine.
    link!(annex: 100, barn: 400)
    assert {:error, _} = Tool.call("workers.start", @brief, ctx)
    assert_received {:asked, "annex", %{"start_id" => ^id}}

    cap!(Workers.cap() + 5)
    serve(%{"annex" => %{accepted() | "admission" => "existing"}, "barn" => accepted()})
    assert {:ok, %{"handle" => "annex/work-7"}} = Tool.call("workers.start", @brief, ctx)
    assert_received {:asked, "annex", %{"start_id" => ^id}}
    refute_received {:asked, "barn", _body}
  end

  test "a start at a named branch goes only where that branch can be had", %{
    ctx: ctx,
    board: board
  } do
    full!()
    serve(%{"annex" => accepted()})
    start = &Tool.call("workers.start", %{"ticket_ref" => &1, "from" => "feat/base"}, ctx)

    # annex would drop the name.
    link!(annex: 400)
    assert {:ok, %{status: "queued"}} = start.("bw-9k1")

    # Nobody else can have a branch that was not pushed.
    link!([annex: 400], %{"start_branch" => true})
    assert {:ok, %{status: "queued"}} = start.("bw-7q2")
    refute_received {:asked, _name, _body}

    refs = Path.join(board, ".git/refs/remotes/origin/feat")
    File.mkdir_p!(refs)
    File.write!(Path.join(refs, "base"), sha())
    assert {:ok, %{"handle" => "annex/work-7"}} = start.("bw-5t1")
    assert_received {:asked, "annex", %{"from" => "feat/base", "place" => "auto"}}
  end

  @tag spec: "ontic.workers.effort"
  test "a start with an effort goes only to a machine that takes one", %{ctx: ctx} do
    full!()
    serve(%{"annex" => accepted(), "barn" => accepted()})
    start = &Tool.call("workers.start", %{"ticket_ref" => &1, "effort" => "high"}, ctx)

    link!(annex: 400)
    assert {:ok, %{status: "queued"}} = start.("bw-9k1")
    refute_received {:asked, _name, _body}
    assert worker!("bw-9k1").effort == "high"

    link!([annex: 400], %{"start_effort" => true})
    assert {:ok, %{"handle" => "annex/work-7"}} = start.("bw-7q2")
    assert_received {:asked, "annex", %{"effort" => "high", "place" => "auto"}}
  end

  describe "the Host saved for workers" do
    @describetag spec: "ontic.workers.host"

    setup do
      worker = Ontic.Agents.get("worker")
      {:ok, _} = Ontic.Agents.update(:owner, worker, %{default_instance: "annex"}, worker.version)
      :ok
    end

    @host %{"start_host" => true}
    @ticket %{"ticket_ref" => "bw-9k1"}

    test "is asked first while this machine has room, and a named machine wins", %{ctx: ctx} do
      link!([annex: 1, barn: 400], @host)
      serve(%{"annex" => accepted(), "barn" => accepted()})

      assert {:ok, %{"handle" => "annex/work-7"} = answer} =
               Tool.call("workers.start", @ticket, ctx)

      assert answer["message"] == "Started on annex, the Host saved for workers."
      assert_received {:asked, "annex", %{"place" => "host", "start_id" => _id}}

      assert {:ok, %{ticket: "bw-7q2"} = here} =
               Tool.call(
                 "workers.start",
                 %{"ticket_ref" => "bw-7q2", "instance" => "homebox"},
                 ctx
               )

      refute to_string(here[:message]) =~ "annex"
      refute_received {:asked, _name, _body}
    end

    test "leaves what it does not take to this machine, which says why", %{ctx: ctx} do
      link!([annex: 400], @host)
      serve(%{"annex" => %{"admission" => "ineligible", "message" => "It has no such repo."}})
      assert {:ok, %{ticket: "bw-9k1"} = here} = Tool.call("workers.start", @ticket, ctx)
      assert here.message =~ "annex was asked first and did not take it: It has no such repo."
      assert_received {:asked, "annex", _body}
      refute_received {:asked, _name, _body}
      assert Repo.all(RemoteNotify) == []

      # The ticket has its worker here now, so that one answers and nobody is asked.
      serve(%{"annex" => accepted()})
      ids = worker!("bw-9k1").start_ids
      assert {:ok, %{ticket: "bw-9k1"} = here} = Tool.call("workers.start", @ticket, ctx)
      assert here.message =~ "did not start there. Its worker is on this machine."
      assert worker!("bw-9k1").start_ids == ids
      assert Repo.aggregate(Workers.Worker, :count) == 1
      refute_received {:asked, _name, _body}
    end

    test "is asked for a ticket and a repo that this machine does not have", %{ctx: ctx} do
      link!([annex: 400], @host)
      serve(%{"annex" => accepted()})
      elsewhere = [%{"ticket_ref" => "far-3x9"}, %{@brief | "repo" => "octocat/elsewhere"}]

      for args <- elsewhere do
        assert {:ok, %{"handle" => "annex/work-7"}} = Tool.call("workers.start", args, ctx)
        assert_received {:asked, "annex", %{"place" => "host"}}
      end

      # Nobody has it: the start here says so, and what the Host said.
      Repo.delete_all(RemoteNotify)
      serve(%{"annex" => %{"admission" => "ineligible", "message" => "It has no such repo."}})

      for args <- elsewhere do
        assert {:error, why} = Tool.call("workers.start", args, ctx)
        assert why =~ ~r/Ontic found no (repo|bw board)/
        assert why =~ "annex was asked first and did not take it: It has no such repo."
      end

      assert Repo.aggregate(Workers.Worker, :count) == 0
    end

    test "gets a ticket that ran here, unless its worker or commits are only here", %{
      ctx: ctx,
      board: board
    } do
      link!([annex: 400], @host)
      serve(%{"annex" => accepted()})

      for {ref, status} <- [{"bw-9k1", :failed}, {"bw-7q2", :queued}, {"bw-5t1", :failed}],
          do: insert_worker!(%{ticket_ref: ref, repo: board, status: status})

      for ref <- ~w(bw-9k1 bw-5t1), do: branch!(board, ref)
      branch!(board, "bw-9k1", "remotes/origin")

      assert {:ok, %{"handle" => "annex/work-7"}} = Tool.call("workers.start", @ticket, ctx)
      assert_received {:asked, "annex", %{"ticket_ref" => "bw-9k1", "place" => "host"}}

      for {ref, why} <- [
            {"bw-7q2", "Its worker is on this machine."},
            {"bw-5t1", "Its branch here has commits that were never pushed."}
          ] do
        {:ok, here} = Tool.call("workers.start", %{"ticket_ref" => ref}, ctx)
        assert here.message =~ why
      end

      refute_received {:asked, _name, _body}
    end

    test "is not asked when it cannot be, and the work starts here", %{ctx: ctx} do
      serve(%{"annex" => accepted()})
      said = "annex is the Host saved for workers, but this one did not start there. "

      start = fn ref ->
        {:ok, here} = Tool.call("workers.start", %{"ticket_ref" => ref}, ctx)
        assert here.ticket == ref
        here.message
      end

      assert start.("bw-9k1") =~ said <> "annex is not linked to this machine."
      link!(annex: 400)
      assert start.("bw-7q2") =~ said <> "annex runs an older Ontic. Update it there."
      link!([annex: 400], @host)
      Ontic.Fleet.Store.update("annex", &%{&1 | status: :offline})
      assert start.("bw-5t1") =~ said <> "annex is out of reach."
      refute_received {:asked, _name, _body}
    end

    test "that does not answer gets the same start again, and nobody else does", %{ctx: ctx} do
      link!([annex: 400, barn: 400], @host)
      serve(%{"annex" => :none, "barn" => accepted()})
      assert {:error, why} = Tool.call("workers.start", @ticket, ctx)
      assert why =~ "annex did not answer, so the work may have started there."
      assert_received {:asked, "annex", %{"start_id" => id}}

      serve(%{"annex" => %{accepted() | "admission" => "existing"}})

      assert {:ok, %{"handle" => "annex/work-7"}} = Tool.call("workers.start", @ticket, ctx)
      assert_received {:asked, "annex", %{"start_id" => ^id, "place" => "host"}}
      refute_received {:asked, "barn", _body}
    end
  end

  test "what may not leave, and a machine that cannot answer a place, ask nobody", %{
    ctx: ctx,
    board: board
  } do
    link!(annex: 400)
    full!()
    serve(%{"annex" => accepted()})

    # Its worker ran here and left a branch that is only here.
    insert_worker!(%{ticket_ref: "bw-9k1", repo: "/tmp/x", status: :failed})
    branch!(board, "bw-9k1")
    args = %{"ticket_ref" => "bw-9k1"}
    assert {:ok, %{status: "queued"}} = Tool.call("workers.start", args, ctx)

    # Named, this machine is meant.
    assert {:ok, %{status: "queued"}} =
             Tool.call("workers.start", %{"ticket_ref" => "bw-7q2", "instance" => "homebox"}, ctx)

    link!([annex: 400], %{"start_places" => false})
    args = %{"ticket_ref" => "bw-5t1"}
    assert {:ok, %{status: "queued"}} = Tool.call("workers.start", args, ctx)
    refute_received {:asked, _name, _body}
  end
end
