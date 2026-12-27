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
