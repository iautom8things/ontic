defmodule OnticWeb.Peer.TicketsControllerTest do
  # What a linked machine reads of the boards here: a page with its filters and counts, a
  # ticket with its body and history, and nothing of a domain the link does not serve.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Bw.{Linked, Store}
  alias Ontic.{FleetStub, Instances}

  defmodule Board do
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", _path, "show", "tk-closed", "--json"]) do
      {:ok,
       Jason.encode!(%{
         "id" => "tk-closed",
         "title" => "Closed work",
         "description" => "The whole story.",
         "status" => "closed"
       })}
    end

    def run(["-C", _path, "history", "tk-1", "--json", "--limit", "30"]),
      do: {:ok, Jason.encode!([%{"timestamp" => "2026-12-08 14:15", "intent" => "Opened"}])}

    def run(_args), do: {:error, "fatal: /srv/boards/secret is locked"}

    @impl Ontic.Bw
    def url(_path, id), do: {:ok, "https://github.com/example/tickets/" <> id}
  end

  defmodule Writes do
    # A bw that tells the test what it was asked to change.
    @behaviour Ontic.Bw

    @ticket %{"id" => "dk-1", "title" => "Sharpen", "status" => "open", "assignee" => "Zuri"}

    @impl Ontic.Bw
    def run(["-C", _path, "show" | _]), do: {:ok, Jason.encode!(@ticket)}
    def run(["-C", _path, "undefer" | _]), do: {:error, "fatal: /srv/boards/desk is locked"}

    def run(["-C", _path | args]) do
      send(Ontic.Env.fetch!(Ontic.Bw)[:test_owner], {:bw, args})

      if hd(args) == "close",
        do: {:ok, Jason.encode!(%{"closed" => [@ticket], "unblocked" => [%{"id" => "dk-2"}]})},
        else: {:ok, Jason.encode!(@ticket)}
    end

    @impl Ontic.Bw
    def url(_path, _id), do: :bare
  end

  setup do
    FleetStub.use_stub!()

    for scope <- [:operator, :agent_work],
        do: FleetStub.write_key!("annex", "#{scope}", scope)

    link!(["work"])

    rows =
      for n <- 1..300 do
        ticket("tk-#{n}", %{
          "priority" => rem(n, 5),
          "updated_at" => "2026-12-07T10:00:00.#{String.pad_leading("#{n}", 3, "0")}Z"
        })
      end

    triage = seed("triage", :work, [ticket("tk-closed", %{"status" => "closed"}) | rows])
    home = seed("home", :personal, [ticket("tk-cook", %{"title" => "Make dinner"})])
    put_env(Ontic.Bw, impl: Board, boards: [{triage, :work}, {home, :personal}])
    :ok
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp seed(slug, domain, tickets) do
    path = "linked-board" |> Ontic.TestTmp.dir!() |> Path.join(slug) |> Ontic.TestTmp.board!()
    Store.put_for_test(%{path: path, slug: slug, name: slug, domain: domain}, tickets)
    path
  end

  defp ticket(id, attrs) do
    Map.merge(%{"id" => id, "title" => "Review " <> id, "status" => "open"}, attrs)
  end

  defp read(path, params, status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/operator/tickets" <> path, params)
    |> json_response(status)
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a page holds the newest tickets, the counts and no body" do
    page = read("", %{"domain" => "work"})

    assert [%{"slug" => "triage", "name" => "triage", "state" => "ready"} = board] =
             page["boards"]

    refute Map.has_key?(board, "path")
    assert %{"total" => 300, "closed" => 1, "rows" => rows} = page
    assert length(rows) == 50
    assert %{"id" => "tk-300", "board" => "triage", "blockers" => []} = first = hd(rows)
    refute Map.has_key?(first, "description")

    second = read("", %{"domain" => "work", "offset" => "50", "limit" => "250"})
    assert length(second["rows"]) == 250
    assert hd(second["rows"])["id"] == "tk-250"

    params = %{"domain" => "work", "priority" => "0", "q" => "tk-1", "sort" => "title"}
    assert %{"total" => total, "rows" => [%{"id" => "tk-10"} | _]} = read("", params)
    assert total == Enum.count(1..300, &(rem(&1, 5) == 0 and "#{&1}" =~ ~r/^1/))
    assert %{"total" => 1} = read("", %{"domain" => "work", "status" => "closed"})
    assert %{"rows" => [], "total" => 0} = read("", %{"domain" => "work", "board" => "home"})
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a ticket comes with its body, and its history on its own" do
    one = &%{"domain" => "work", "board" => "triage", "id" => &1}

    assert %{"ticket" => ticket, "url" => "https://github.com/" <> _} =
             read("/one", one.("tk-closed"))

    assert %{"description" => "The whole story.", "body_loaded?" => true} = ticket
    assert %{"history" => [%{"intent" => "Opened"}]} = read("/history", one.("tk-1"))
    assert %{"ticket" => nil} = read("/one", one.("tk-none"))

    # What bw printed can name a folder here, so it stays here.
    assert %{"error" => why} = read("/history", one.("tk-2"), 422)
    refute why =~ "/srv"
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "only the owner's key reads, and only a domain that the link serves" do
    assert %{"error" => why} = read("", %{"domain" => "personal"}, 422)
    assert why =~ "does not let annex see those tickets"
    assert read("", %{}, 422)

    # A board of the other domain is as unknown as one that is not there.
    cook = %{"domain" => "work", "board" => "home", "id" => "tk-cook"}
    assert %{"ticket" => nil} == read("/one", cook)
    assert read("", %{"domain" => "work"}, 403, "agent_work")

    link!(["work", "personal"])
    assert %{"rows" => [%{"id" => "tk-cook"}]} = read("", %{"domain" => "personal"})
  end

  @tag spec: "ontic.web.shell.req.linked_ticket_writes"
  test "a change runs once as the owner, and only on a board of a domain that the link serves" do
    path = "linked-writes" |> Ontic.TestTmp.dir!() |> Path.join("desk") |> Ontic.TestTmp.board!()
    put_env(Ontic.Bw, impl: Writes, boards: [{path, :work}], test_owner: self())
    Store.put_for_test(%{path: path, slug: "desk", name: "desk", domain: :work}, [])
    send = &change(Map.merge(%{"domain" => "work", "board" => "desk", "id" => "dk-1"}, &1), &2)

    label = %{"act" => "label", "params" => %{"add" => ["billing"]}}
    assert %{"id" => "dk-1"} = send.(label, 200)
    assert_received {:bw, ["label", "dk-1", "+billing", "--json"]}

    edit = %{"act" => "edit", "params" => %{"title" => "New", "path" => "/etc"}}
    assert %{"id" => "dk-1"} = send.(edit, 200)
    assert_received {:bw, ["update", "dk-1", "--json", "--title", "New"]}

    dependency = %{"action" => "add", "side" => "blocker", "other" => "dk-2"}
    assert %{"id" => "dk-1"} = send.(%{"act" => "dependency", "params" => dependency}, 200)
    assert_received {:bw, ["dep", "add", "dk-1", "blocks", "dk-1"]}
    assert send.(%{"act" => "dependency", "params" => %{dependency | "side" => "both"}}, 422)

    # A close says what Undo needs, and Undo gives the assignee back.
    close = %{"act" => "close", "params" => %{"reason" => "Done"}}
    assert %{"checkpoint" => checkpoint, "unblocked" => 1} = send.(close, 200)
    assert %{"id" => "dk-1"} = send.(%{"act" => "undo", "params" => checkpoint}, 200)
    assert_received {:bw, ["update", "dk-1", "--json", "--assignee", "Zuri"]}
    stale = %{checkpoint | "version" => "older"}
    assert %{"changed_since" => true} = send.(%{"act" => "undo", "params" => stale}, 200)

    assert %{"error" => "Write a comment first."} =
             send.(%{"act" => "comment", "params" => %{"text" => " "}}, 422)

    # What bw printed stays here.
    assert %{"error" => why} = send.(%{"act" => "undefer", "params" => %{}}, 422)
    refute why =~ "/srv"

    for {fields, key, status} <- [
          {%{"domain" => "personal"}, "operator", 422},
          {%{"board" => "home"}, "operator", 422},
          {%{"act" => "sync"}, "operator", 422},
          {%{"id" => nil}, "operator", 422},
          {%{}, "agent_work", 403}
        ],
        do: assert(send.(label |> Map.merge(fields) |> Map.put("key", key), status))

    refute_received {:bw, ["label" | _]}
  end

  @tag spec: "ontic.web.shell.req.linked_ticket_writes"
  test "a board syncs, and one the owner added moves to a domain that the link serves" do
    dir = Ontic.TestTmp.dir!("linked-boards")
    [fixed, added] = for slug <- ~w(fixed added), do: Ontic.TestTmp.board!(Path.join(dir, slug))
    put_env(Ontic.Bw, impl: Writes, boards: [{fixed, :work}], test_owner: self())
    {:ok, _board} = Ontic.Bw.add_board_path(:owner, added, :work, watch_on_home: false)

    for {path, slug, configured?} <- [{fixed, "fixed", true}, {added, "added", false}] do
      board = %{path: path, slug: slug, name: slug, domain: :work, configured?: configured?}
      Store.put_for_test(board, [])
    end

    board = &Map.merge(%{"domain" => "work", "board" => &1}, &2)
    sync = %{"act" => "sync_board", "params" => %{}}
    assert %{} = change(board.("fixed", sync), 200)
    assert_received {:bw, ["sync"]}

    for fields <- [%{"board" => "home"}, %{"domain" => "personal"}],
        do: assert(change(Map.merge(board.("fixed", sync), fields), 422))

    move = %{"act" => "board_domain", "params" => %{"to" => "personal"}}
    # The link is for work, so nothing goes where it could not come back from.
    assert %{"error" => why} = change(board.("added", move), 422)
    assert why =~ "does not let annex"

    link!(["work", "personal"])
    assert %{"error" => why} = change(board.("fixed", move), 422)
    refute why =~ dir
    assert %{} = change(board.("added", move), 200)
    assert Ontic.Repo.get_by!(Ontic.Bw.Board, path: added).domain == :personal
    change(board.("added", move) |> Map.put("key", "agent_work"), 403)
    refute_received {:bw, ["sync"]}
  end

  defp change(params, status) do
    {key, params} = Map.pop(params, "key", "operator")

    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :post, "/peer/v1/operator/tickets/change", params)
    |> json_response(status)
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a board of a repository that the asking machine has too stays out until it is picked" do
    path = Ontic.TestTmp.dir!("held-board") |> Path.join("shared")
    File.mkdir_p!(path)

    for args <- [
          ["init", "-q"],
          ["remote", "add", "origin", "https://github.com/northwind/shared.git"]
        ],
        do: {_out, 0} = System.cmd("git", args, cd: path)

    board = %{path: path, slug: "shared", name: "shared", domain: :work}
    Store.put_for_test(board, [ticket("sh-1", %{})])

    held = Linked.held(:work)
    refute held =~ "northwind"
    ask = &Linked.answer("tickets", :work, Map.merge(%{"q" => "sh-1", "held" => held}, &1))
    assert {:ok, %{"total" => 0, "boards" => boards}} = ask.(%{})
    assert "shared" in Enum.map(boards, & &1["slug"])
    assert {:ok, %{"total" => 1}} = ask.(%{"board" => "shared"})
  end
end
