defmodule OnticWeb.LinkedTerminalTest do
  # Two linked installations on real sockets. A thread there has terminals, and the page is here.
  use Ontic.DataCase, async: true

  import Ontic.AccountsFixtures
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{
    Accounts,
    FleetStub,
    HostFiles,
    Instances,
    LinkInMiddle,
    Projects,
    SecondInstall,
    Terminals,
    Threads
  }

  alias Ontic.Accounts.{Devices, Scope, UserToken}
  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.Fleet.{Links, Manager, Store}
  alias Ontic.Terminals.Linked
  alias OnticWeb.LinkedTerminalSocket

  @moduletag :web_platform
  @moduletag spec: "ontic.terminals.linked"

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    Ontic.TestEnv.put(Terminals, backends: [{"fake", Fake}], on?: true)
    paths = Keyword.put(Ontic.Env.get(Ontic.Paths), :state, Ontic.TestTmp.dir!("linked-terminal"))
    Ontic.TestEnv.put(Ontic.Paths, paths)

    there =
      SecondInstall.start!("annex", fn conn ->
        OnticWeb.AgentEndpoint.call(conn, OnticWeb.AgentEndpoint.init([]))
      end)

    middle = LinkInMiddle.start!(there.port)
    SecondInstall.link!(%{there | port: middle.port}, "one-key")
    allow!(there, true)
    thread = thread!("Oakfield", :work)
    %{there: there, middle: middle, thread: thread, slug: thread.id}
  end

  # A test keeps the name of its project until it ends, and two that share one can deadlock.
  defp thread!(name, domain) do
    slug = String.downcase(name)
    n = System.unique_integer([:positive])
    project = %{name: "#{name} #{n}", slug: "#{slug}-#{n}", domain: domain}
    {:ok, project} = Projects.create(:owner, project)
    login = %{harness: :claude, profile: "work", title: name <> " plan"}
    {:ok, thread} = Threads.create(project, login, by: :owner)
    thread |> Ecto.Changeset.change(worktree: "/work/" <> slug) |> Repo.update!()
  end

  # As the owner's editor would, and the page's Check now after it.
  defp allow!(there, on?) do
    SecondInstall.at(there, fn ->
      change =
        &{:ok,
         Enum.map(&1, fn link ->
           Map.merge(link, %{"may_terminal_here" => on?, "terminals_off" => not on?})
         end)}

      :ok = HostFiles.update_json(Instances.peers_path(), [], change)
      Manager.check_now()
    end)
  end

  defp terminal!(c) do
    {:ok, terminal} = Linked.create("annex", c.slug)
    %{terminal | backend_ref: Terminals.get(terminal.id).backend_ref}
  end

  ## A browser

  defp signed_in! do
    user = owner_fixture()
    sign_in = Accounts.generate_user_session_token(user)
    device = Devices.meet(Repo.one!(UserToken.by_token_query(sign_in)), "Safari")
    endpoint = &OnticWeb.Endpoint.call(&1, OnticWeb.Endpoint.init([]))
    %{scope: Scope.for_user(user, device), device: device, port: SecondInstall.serve!(endpoint)}
  end

  defp connect(page, slug, id, instance \\ "annex") do
    {:ok, token} = LinkedTerminalSocket.token(page.scope, instance, slug, id)
    path = "/live/linked-terminal/websocket?" <> URI.encode_query(%{token: token, vsn: "2.0.0"})
    options = [mode: :passive, protocols: [:http1]]
    {:ok, conn} = Mint.HTTP.connect(:http, "localhost", page.port, options)
    headers = [{"origin", "http://localhost:#{page.port}"}]
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, headers)
    answer(conn, ref, [])
  end

  defp answer(conn, ref, seen) do
    {:ok, conn, parts} = Mint.WebSocket.recv(conn, 0, 10_000)
    seen = seen ++ parts

    if {:done, ref} in seen do
      {:status, _, status} = List.keyfind(seen, :status, 0)
      {:headers, _, headers} = List.keyfind(seen, :headers, 0)
      {:ok, conn, websocket} = Mint.WebSocket.new(conn, ref, status, headers)
      early = for {:data, _, data} <- seen, into: "", do: data
      decode(%{conn: conn, ref: ref, websocket: websocket, frames: []}, early)
    else
      answer(conn, ref, seen)
    end
  end

  defp decode(browser, data) do
    {:ok, websocket, frames} = Mint.WebSocket.decode(browser.websocket, data)
    %{browser | websocket: websocket, frames: browser.frames ++ frames}
  end

  defp next(%{frames: [frame | rest]} = browser) do
    frame = with {:text, text} <- frame, do: Jason.decode!(text)
    {frame, %{browser | frames: rest}}
  end

  defp next(browser) do
    {:ok, conn, parts} = Mint.WebSocket.recv(browser.conn, 0, 10_000)
    data = for {:data, _, data} <- parts, into: "", do: data
    next(decode(%{browser | conn: conn}, data))
  end

  defp say(browser, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(browser.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(browser.conn, browser.ref, data)
    %{browser | conn: conn, websocket: websocket}
  end

  defp until(browser, wanted) do
    case next(browser) do
      {^wanted, browser} -> browser
      {{:close, _, _} = close, _browser} -> flunk("closed with #{inspect(close)}")
      {_other, browser} -> until(browser, wanted)
    end
  end

  # Tries again until the link is back, as the page does.
  defp back(page, slug, id, tries \\ 500) when tries > 0 do
    case next(connect(page, slug, id)) do
      {{:close, 4404, "offline"}, _browser} -> back(page, slug, id, tries - 1)
      {{:close, 1012, _}, _browser} -> back(page, slug, id, tries - 1)
      {%{"type" => _}, browser} -> until(browser, %{"type" => "seed_end"})
    end
  end

  # Skips what came before the end.
  defp closed(browser) do
    case next(browser) do
      {{:close, code, why}, _browser} -> {code, why}
      {_frame, browser} -> closed(browser)
    end
  end

  test "a terminal there is typed in from here, and ends here with its program", c do
    page = signed_in!()
    terminal = terminal!(c)
    assert %{title: "shell", cwd: "/work/oakfield", domain: :work, access: :private} = terminal
    Fake.print(terminal.backend_ref, "hello ")

    browser = connect(page, c.slug, terminal.id)
    browser = until(browser, {:binary, "hello "})
    browser = until(browser, %{"type" => "seed_end"})
    browser = say(browser, {:binary, "ls\r"})
    browser = say(browser, {:text, Jason.encode!(%{type: :paste, text: "größer"})})
    assert eventually(fn -> {:paste, "größer"} in Fake.inputs(terminal.backend_ref) end)
    assert {:bytes, "ls\r"} in Fake.inputs(terminal.backend_ref)

    Fake.print(terminal.backend_ref, "world")
    browser = until(browser, {:binary, "world"})
    Fake.exit_program(terminal.backend_ref, 3)
    assert {4410, _} = closed(browser)
    assert {:ok, [%{last_exit_code: 3, closed_at: %DateTime{}}]} = Linked.shown("annex", c.slug)
  end

  test "a ping with a time comes back from there, one without gets no answer", c do
    page = signed_in!()
    browser = page |> connect(c.slug, terminal!(c).id) |> until(%{"type" => "seed_end"})
    browser = say(browser, {:text, ~s({"type":"ping"})})
    browser = say(browser, {:text, ~s({"type":"ping","at":1234.5})})
    until(browser, %{"type" => "pong", "at" => 1234.5})
  end

  test "what they type while the link stalls and breaks comes once or never, and never later",
       c do
    page = signed_in!()
    terminal = terminal!(c)
    typed = fn -> for {:bytes, text} <- Fake.inputs(terminal.backend_ref), into: "", do: text end
    browser = page |> connect(c.slug, terminal.id) |> until(%{"type" => "seed_end"})
    browser = say(browser, {:binary, "git st"})
    assert eventually(fn -> typed.() == "git st" end)

    # The bytes wait in the middle of the link when it breaks.
    LinkInMiddle.stall(c.middle)
    browser = say(browser, {:binary, "ash dr"})
    assert eventually(fn -> LinkInMiddle.held(c.middle) > 0 end)
    LinkInMiddle.cut(c.middle)
    assert {1012, _} = closed(browser)

    say(back(page, c.slug, terminal.id), {:binary, "atus\r"})
    assert eventually(fn -> typed.() == "git status\r" end)
  end

  test "a page here lists, shares, opens again and ends what is there", c do
    assert {:ok, []} = Linked.shown("annex", c.slug)
    %{id: id} = terminal = terminal!(c)
    assert {:ok, [%{id: ^id, backend_ref: nil}]} = Linked.shown("annex", c.slug)
    assert :ok = Linked.share("annex", c.slug, id, :read)
    assert {:ok, [%{access: :read}]} = Linked.shown("annex", c.slug)
    assert :ok = Linked.open_native("annex", c.slug, id)
    assert {:error, :no_such_terminal} = Linked.create("annex", c.slug, id)

    Terminals.closed(terminal.id, 1)
    assert {:ok, %{id: new, title: "shell"}} = Linked.create("annex", c.slug, id, {53, 14})
    assert {:ok, %{size: {53, 14}}} = new |> Terminals.get() |> Terminals.facts()
    assert {:ok, [%{id: ^new}]} = Linked.shown("annex", c.slug)
    assert :ok = Linked.close("annex", c.slug, new)

    for _ <- 1..Terminals.most(), do: terminal!(c)
    assert {:error, :full} = Linked.create("annex", c.slug)
  end

  test "an agent's own chat there has terminals too, apart from those of its threads", c do
    agent = Ontic.Agents.get("triage-pm")
    assert {:ok, %{id: id}} = Linked.create("annex", agent.slug)
    assert {:ok, [%{id: ^id}]} = Linked.shown("annex", agent.slug)
    assert Terminals.key(Terminals.get(id)) == "chat:" <> agent.id
    # The ones of a thread are not among them.
    assert {:ok, []} = Linked.shown("annex", c.slug)
    page = signed_in!()
    page |> connect(agent.slug, id) |> until(%{"type" => "seed_end"})
  end

  test "nothing is there for a link that the owner has not allowed it", c do
    page = signed_in!()
    terminal = terminal!(c)
    allow!(c.there, false)

    for asked <- [
          Linked.shown("annex", c.slug),
          Linked.create("annex", c.slug),
          Linked.share("annex", c.slug, terminal.id, :read),
          Linked.open_native("annex", c.slug, terminal.id),
          Linked.close("annex", c.slug, terminal.id)
        ],
        do: assert(asked == {:error, :not_allowed})

    assert closed(connect(page, c.slug, terminal.id)) == {4404, "not_allowed"}
    assert %{access: :private, closed_at: nil} = Terminals.get(terminal.id)
  end

  test "taking the switch or the domain back closes an open terminal at once", c do
    page = signed_in!()
    terminal = terminal!(c)
    browser = page |> connect(c.slug, terminal.id) |> until(%{"type" => "seed_end"})
    allow!(c.there, false)
    assert closed(browser) == {4404, "not_allowed"}

    allow!(c.there, true)
    browser = page |> connect(c.slug, terminal.id) |> until(%{"type" => "seed_end"})
    name = Instances.name()
    personal = SecondInstall.entry(name, "", ["personal"])
    :ok = SecondInstall.at(c.there, fn -> Links.save(name, personal) end)
    assert closed(browser) == {4404, "not_allowed"}
    assert {:error, :not_allowed} = Linked.shown("annex", c.slug)

    # The program runs on.
    assert %{closed_at: nil} = Terminals.get(terminal.id)
  end

  test "a terminal of another thread or none is no such terminal", c do
    page = signed_in!()
    terminal = terminal!(c)
    other = thread!("Quillfeather", :personal)
    gone = {4404, "no_such_terminal"}
    assert closed(connect(page, other.id, terminal.id)) == gone
    assert closed(connect(page, c.slug, Ecto.UUID.generate())) == gone
    assert {:error, :no_such_terminal} = Linked.close("annex", other.id, terminal.id)
    assert Terminals.get(terminal.id)
  end

  test "a terminal opened while its thread was personal stays away from a link for work alone",
       c do
    page = signed_in!()
    %{id: id} = terminal = terminal!(c)
    terminal.id |> Terminals.get() |> Ecto.Changeset.change(domain: :personal) |> Repo.update!()

    # A link with both domains goes on with it.
    assert {:ok, [%{id: ^id}]} = Linked.shown("annex", c.slug)
    assert {:ok, [%{id: ^id}]} = OnticWeb.TerminalList.there("annex")

    name = Instances.name()
    work = SecondInstall.entry(name, "", ["work"])
    :ok = SecondInstall.at(c.there, fn -> Links.save(name, work) end)
    allow!(c.there, true)
    assert {:ok, []} = Linked.shown("annex", c.slug)
    assert {:ok, []} = OnticWeb.TerminalList.there("annex")
    assert {:error, :no_such_terminal} = Linked.close("annex", c.slug, id)
    assert closed(connect(page, c.slug, id)) == {4404, "no_such_terminal"}
    assert %{closed_at: nil} = Terminals.get(id)
  end

  test "a project that the owner only opened to the link gives no terminal", c do
    name = Instances.name()
    entry = %{SecondInstall.entry(name, "", ["personal"]) | shared_projects: "full"}
    :ok = SecondInstall.at(c.there, fn -> Links.save(name, entry) end)
    project = Projects.get(c.thread.project_id, as: :owner)
    {:ok, _} = Projects.update_autonomy(:owner, project, %{"linked_messages" => true})
    assert {:error, :not_allowed} = Linked.shown("annex", c.slug)
  end

  test "signing out here closes it, and a token counts for its device alone", c do
    page = signed_in!()
    terminal = terminal!(c)
    browser = page |> connect(c.slug, terminal.id) |> until(%{"type" => "seed_end"})
    OnticWeb.Endpoint.broadcast(Devices.topic(page.device), "disconnect", %{})
    assert {4401, _} = closed(browser)
    assert LinkedTerminalSocket.connect(%{params: %{"token" => "made up"}}) == :error
  end

  test "away, one way and an older Ontic are three answers", c do
    page = signed_in!()
    id = Ecto.UUID.generate()
    Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 13))
    assert {:error, :updating} = Linked.shown("annex", c.slug)
    assert closed(connect(page, c.slug, id)) == {4404, "updating"}

    stop_supervised!({Ontic.Fleet.Peer, "annex"})
    assert {:error, :offline} = Linked.shown("annex", c.slug)
    assert closed(connect(page, c.slug, id)) == {4404, "offline"}
  end
end
