defmodule Ontic.Tools.ActsElsewhereTest do
  # What agents' tools do on a linked machine (ontic.tools.acts_elsewhere). The other machine is
  # this one: each request goes to its own agent endpoint.
  use OnticWeb.ConnCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.tools.acts_elsewhere"

  import Ontic.ToolsHelpers, only: [session!: 2, ctx: 1]

  alias Ontic.{Domains, FleetStub, Instances, Repo, TestTmp, Tools}
  alias Ontic.Fleet.{AgentRpc, Once}
  alias Ontic.Pending.Item

  defmodule Board do
    # A bw with one ticket on each board, which writes down what else it is told to do.
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", path, "show", id | _]) do
      if id in [ticket(path)["id"], ticket(path)["id"] <> "b"],
        do: {:ok, Jason.encode!(%{ticket(path) | "id" => id})},
        else: {:error, ~s|bw show failed (exit 1): error: no issue found matching "#{id}"|}
    end

    def run(["-C", path, act | args]) do
      File.write!(Path.join(path, "done"), Enum.join([act | args], " ") <> "\n", [:append])

      if act == "close",
        do: {:ok, Jason.encode!(%{"closed" => [ticket(path)], "unblocked" => []})},
        else: {:ok, Jason.encode!(ticket(path))}
    end

    @impl Ontic.Bw
    def url(_path, _id), do: :bare

    defp ticket(path) do
      name = Path.basename(path)
      %{"id" => name <> "-1", "title" => "Sharpen " <> name, "status" => "open"}
    end
  end

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.clean_secrets(%{})
    s = Ontic.ToolsHelpers.seed!()
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    FleetStub.write_key!("annex", "made-up-work", :agent_work)
    FleetStub.write_key!("annex", "made-up-personal", :agent_personal)

    dir = TestTmp.dir!("acts-there")
    [oak, quill] = for name <- ~w(oak quill), do: TestTmp.board!(Path.join(dir, name))
    Ontic.ToolsHelpers.put_env(Ontic.Bw, boards: [{oak, :work}, quill], impl: Board)
    Req.Test.stub(Ontic.Req, &answered/1)
    link!([:work, :personal])

    {:ok, s: s, dir: dir, oak: oak, quill: quill}
  end

  # What this machine's own agent endpoint answers.
  defp answered(conn) do
    answer = asked(conn)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(answer.status, answer.resp_body)
  end

  defp asked(conn) do
    [key] = get_req_header(conn, "authorization")
    {:ok, body, _conn} = Plug.Conn.read_body(conn)
    ask(conn.request_path, body, key)
  end

  defp ask(path, body, key) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", key)
    |> put_req_header("x-ontic-agent", "bridge-pm")
    |> put_req_header("x-ontic-session", Ecto.UUID.generate())
    |> put_req_header("content-type", "application/json")
    |> dispatch(OnticWeb.AgentEndpoint, :post, path, body)
  end

  defp link!(domains, more \\ %{}) do
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    entry = Map.merge(%{name: "annex", ssh_target: "me@annex", allowed_domains: domains}, more)
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp caller(s, domain) do
    s.pm |> session!(%{profile: to_string(domain), harness: :claude, project_id: nil}) |> ctx()
  end

  defp there(ctx, tool, args), do: Tools.call(ctx, tool, Map.put(args, "instance", "annex"))

  defp done(board) do
    case File.read(Path.join(board, "done")) do
      {:ok, lines} -> String.split(lines, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  test "an agent changes the tickets there, each change once and under its name", c do
    ctx = caller(c.s, :work)

    for {tool, args, told} <- [
          {"bw.create", %{"board" => c.oak, "title" => "Oil the gate"},
           "create Oil the gate --json"},
          {"bw.update", %{"id" => "oak-1", "priority" => 1}, "update oak-1 --json --priority 1"},
          {"bw.label", %{"id" => "oak-1", "add" => ["green"]}, "label oak-1 +green --json"},
          {"bw.comment", %{"id" => "oak-1", "text" => "Done"},
           "comment oak-1 Done -a bridge-pm on annex --json"},
          {"bw.close", %{"id" => "oak-1", "reason" => "Oiled"},
           "close oak-1 --json --reason Oiled"},
          {"bw.reopen", %{"id" => "oak-1"}, "reopen oak-1 --json"},
          {"bw.dep", %{"action" => "add", "blocker" => "oak-1b", "blocked" => "oak-1"},
           "dep add oak-1b blocks oak-1"}
        ] do
      before = done(c.oak)
      assert {:ok, %{"instance" => "annex"} = answer} = there(ctx, tool, args)
      assert done(c.oak) -- before == [told]
      if tool != "bw.dep", do: assert(%{"ticket" => %{"id" => "oak-1"}} = answer)
    end

    assert done(c.quill) == []

    # Its own machine keeps no ticket of another one as opened here.
    output = ~s|{"ticket":{"id":"oak-1"}}|
    assert ["oak-1"] = Ontic.Bw.Opened.ids("mcp__ontic__bw_create", %{}, output)
    assert [] = Ontic.Bw.Opened.ids("mcp__ontic__bw_create", %{"instance" => "annex"}, output)
  end

  test "an answer that gets lost is asked for again, and the change is done once", c do
    ctx = caller(c.s, :work)
    comment = %{"id" => "oak-1", "text" => "Done"}

    Req.Test.stub(Ontic.Req, fn conn ->
      if done(c.oak) == [],
        do: asked(conn) && send_resp(conn, 502, ""),
        else: answered(conn)
    end)

    assert {:ok, %{"ticket" => %{"id" => "oak-1"}}} = there(ctx, "bw.comment", comment)
    assert [_once] = done(c.oak)

    # The same words in a new call are a new comment.
    Req.Test.stub(Ontic.Req, &(asked(&1) && send_resp(&1, 502, "")))
    assert {:error, why} = there(ctx, "bw.comment", comment)
    assert why =~ "It may have been done there. Look before you try again."
    assert [_once, _new] = done(c.oak)
  end

  test "a board that the link may not see reads as one that is not there", c do
    link!([:work])
    ctx = caller(c.s, :work)
    off = TestTmp.board!(Path.join(c.dir, "off"))
    items = Repo.aggregate(Item, :count)

    for board <- [c.quill, off, "/nowhere"] do
      assert {:error, why} = there(ctx, "bw.create", %{"board" => board, "title" => "Hello"})
      assert why =~ "You can use no board #{board} there."
      assert {:error, ^why} = there(ctx, "bw.reopen", %{"board" => board, "id" => "oak-1"})
    end

    for id <- ~w(quill-1 elm-1) do
      assert {:error, why} = there(ctx, "bw.close", %{"id" => id})
      assert why == "You can read no ticket #{id} there."
    end

    assert {:error, "Name the board." <> _} = there(ctx, "bw.create", %{"title" => "Hello"})
    assert done(c.oak) ++ done(c.quill) == []
    # Nobody is asked to add the one that is not listed.
    assert Repo.aggregate(Item, :count) == items
    assert Ontic.Bw.add_board_item(off) == nil
  end

  test "a work key changes nothing personal over a link for both", c do
    assert {:error, _} = there(caller(c.s, :work), "bw.close", %{"id" => "quill-1"})
    assert done(c.quill) == []
    assert {:ok, _} = there(caller(c.s, :personal), "bw.close", %{"id" => "quill-1"})
    assert ["close quill-1 --json"] = done(c.quill)
  end

  test "an agent changes nothing over a link for the other domain alone", c do
    for {domain, only} <- [personal: :work, work: :personal] do
      link!([only])
      ctx = caller(c.s, domain)
      assert {:error, why} = there(ctx, "bw.comment", %{"id" => "oak-1", "text" => "Hello"})
      assert why =~ "annex holds only #{only} tickets"
    end

    assert done(c.oak) ++ done(c.quill) == []
  end

  test "a machine that starts nothing for others and one on an older Ontic say so", c do
    ctx = caller(c.s, :work)
    link!([:work], %{may_start_here: false})
    assert {:error, why} = there(ctx, "bw.close", %{"id" => "oak-1"})
    refute why =~ "may have been done"
    assert done(c.oak) == []

    link!([:work])
    Req.Test.stub(Ontic.Req, &send_resp(&1, 404, ""))
    assert {:error, why} = there(ctx, "bw.close", %{"id" => "oak-1"})
    assert why =~ "annex runs an Ontic without that request yet."
  end

  test "a machine that only connects here is sent nothing, and the answer says so", c do
    link!([:work], %{enabled: false, they_connect: true, ssh_target: nil})
    ctx = caller(c.s, :work)
    assert {:error, why} = there(ctx, "bw.close", %{"id" => "oak-1"})

    assert why =~
             "This machine cannot open a connection to annex, so that does not work from here."

    refute why =~ "may have been done"
    assert done(c.oak) == []
  end

  test "it takes only the acts it knows, each with an id", c do
    close = %{"args" => %{"id" => "oak-1"}, "request" => Ecto.UUID.generate()}
    {:ok, peer} = AgentRpc.peer("annex")
    from = %{agent: "bridge-pm", session_id: Ecto.UUID.generate()}
    post = &AgentRpc.request(peer, :work, :post, "/tools/" <> &1, &2, from)

    assert {:error, "annex runs an Ontic without that request" <> _} = post.("bw.list", close)
    assert {:error, "Send an id" <> _} = post.("bw.close", Map.delete(close, "request"))
    assert done(c.oak) == []

    assert {:ok, first} = post.("bw.close", close)
    assert {:ok, ^first} = post.("bw.close", close)
    assert [_once] = done(c.oak)
  end

  test "a request that broke off is not done again, and another machine has ids of its own" do
    id = Ecto.UUID.generate()
    act = fn -> send(self(), :ran) && {:ok, %{done: true}} end

    assert_raise RuntimeError, fn -> Once.run("annex", id, fn -> raise "broke off" end) end
    assert {:error, "This may have been done." <> _} = Once.run("annex", id, act)
    refute_received :ran

    assert {:ok, %{done: true}} = Once.run("shed", id, act)
    assert {:ok, %{"done" => true}} = Once.run("shed", id, act)
    assert_received :ran
    refute_received :ran

    old = DateTime.add(DateTime.utc_now(), -8, :day)
    Repo.update_all(Once, set: [inserted_at: old])
    Once.run("annex", Ecto.UUID.generate(), act)
    assert Repo.aggregate(Once, :count) == 1
  end
end
