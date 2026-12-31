defmodule Ontic.Tools.ReadsElsewhereTest do
  # What agents' tools read on a linked machine (ontic.tools.reads_elsewhere). The other machine
  # is this one: each request goes to its own agent endpoint, so a test can hold the answer over
  # the link against the one here.
  use OnticWeb.ConnCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.tools.reads_elsewhere"

  import Ontic.ToolsHelpers, only: [session!: 2, ctx: 1]

  alias Ontic.{Agents, Domains, FleetStub, Instances, Memory, Projects, Tools}
  alias Ontic.Fleet.{AgentRpc, Line}

  defmodule Board do
    # A bw with one ticket on each board.
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", path, "list" | args]) do
      all? = "--all" in args
      closed = if all?, do: [Map.put(ticket(path), "status", "closed")], else: []
      {:ok, Jason.encode!([ticket(path) | closed])}
    end

    def run(["-C", path, "show", id | _]) do
      cond do
        Path.basename(path) == "stuck" ->
          {:error, "bw did not finish within 10 ms."}

        ticket(path)["id"] == id ->
          {:ok, Jason.encode!(ticket(path))}

        true ->
          {:error, ~s|bw show failed (exit 1): error: no issue found matching "#{id}"|}
      end
    end

    def run(["-C", path, "history" | _]),
      do: {:ok, Jason.encode!([%{"intent" => "Opened " <> ticket(path)["id"]}])}

    @impl Ontic.Bw
    def url(_path, _id), do: :bare

    defp ticket(path) do
      name = Path.basename(path)

      %{
        "id" => name <> "-1",
        "title" => "Sharpen " <> name,
        "status" => "open",
        "description" => name
      }
    end
  end

  @tools ~w(projects.list status.project status.agents agents.get)

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.clean_secrets(%{})
    s = Ontic.ToolsHelpers.seed!()
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    FleetStub.write_key!("annex", "made-up-work", :agent_work)
    FleetStub.write_key!("annex", "made-up-personal", :agent_personal)

    Req.Test.stub(Ontic.Req, fn conn ->
      [key] = get_req_header(conn, "authorization")

      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", key)
      |> put_req_header("x-ontic-agent", "bridge-pm")
      |> put_req_header("x-ontic-session", Ecto.UUID.generate())
      |> dispatch(
        OnticWeb.AgentEndpoint,
        :get,
        conn.request_path,
        Plug.Conn.Query.decode(conn.query_string)
      )
      |> then(
        &(conn
          |> put_resp_content_type("application/json")
          |> send_resp(&1.status, &1.resp_body))
      )
    end)

    {:ok, s: s, work: world!("Oakfield", :work), personal: world!("Quillfeather", :personal)}
  end

  defp link!(domains) do
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  # A project with its PM, on the login of its domain.
  defp world!(name, domain) do
    slug = String.downcase(name)
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: to_string(domain),
        permission: :ask,
        instructions: "Lead " <> name <> "."
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: agent.id})
    %{name: name, slug: slug, project: project, agent: agent}
  end

  # A PM that may also read agents.
  defp caller(s, domain) do
    ctx =
      s.pm |> session!(%{profile: to_string(domain), harness: :claude, project_id: nil}) |> ctx()

    %{ctx | version: %{ctx.version | tools: ["agents.get" | ctx.version.tools]}}
  end

  # As JSON, since that is how an agent reads either.
  defp json({:ok, answer}), do: {:ok, answer |> Jason.encode!() |> Jason.decode!()}
  defp json(error), do: error

  defp here(ctx, tool, args), do: ctx |> Tools.call(tool, args) |> json()

  defp there(ctx, tool, args),
    do: ctx |> Tools.call(tool, Map.put(args, "instance", "annex")) |> json()

  defp args("status.project", its), do: %{"project" => its.slug}
  defp args("agents.get", its), do: %{"agent" => its.agent.slug}
  defp args(_list, _its), do: %{}

  test "over a link for both an agent reads there what it reads here", c do
    link!([:work, :personal])

    for domain <- [:work, :personal], tool <- @tools do
      ctx = caller(c.s, domain)
      its = c[domain]
      assert {:ok, here} = here(ctx, tool, args(tool, its))
      assert {:ok, there} = there(ctx, tool, args(tool, its))
      assert %{"instance" => "annex", "read_at" => _} = there

      # The pages of a project lead there from here, and an agent has one only at home.
      plain = &(&1 |> Map.drop(~w(instance read_at linked)) |> without_paths())
      assert plain.(there) == plain.(here)
      refute inspect(there) =~ ~s("/agents/)
    end

    assert {:ok, %{"projects" => rows}} =
             there(caller(c.s, :work), "projects.list", %{"query" => "oakf", "limit" => 1})

    assert [%{"path" => "/instances/annex/projects/oakfield", "lead_agent_slug" => "oakfield-pm"}] =
             rows
  end

  # The other machine does not say which agent of a project leads it by an id.
  defp without_paths(%{} = map) do
    for {key, value} <- map,
        key not in ~w(path lead_agent_id handover_from),
        into: %{},
        do: {key, without_paths(value)}
  end

  defp without_paths(rows) when is_list(rows), do: Enum.map(rows, &without_paths/1)
  defp without_paths(value), do: value

  for {only, other} <- [work: :personal, personal: :work] do
    test "over a link for #{only} alone nothing #{other} goes out, and nothing says so", c do
      {seen, closed} = {c[unquote(only)], c[unquote(other)]}
      link!([unquote(only)])
      ctx = caller(c.s, unquote(only))

      for tool <- @tools do
        assert {:ok, answer} = there(ctx, tool, args(tool, seen))
        assert inspect(answer) =~ ~r/#{seen.name}/i

        refute inspect(answer, limit: :infinity, printable_limit: :infinity) =~
                 ~r/#{closed.name}/i

        # The same over the stream that the other machine holds open.
        ask = %{
          "kind" => "tools/" <> tool,
          "domain" => to_string(unquote(only)),
          "params" => args(tool, seen)
        }

        assert {200, line} = Line.answer("annex", ask)

        assert Jason.decode!(line) |> without_paths() ==
                 answer |> Map.drop(~w(instance read_at)) |> without_paths()
      end

      assert {:ok, %{"projects" => []}} = there(ctx, "projects.list", %{"query" => closed.slug})

      for tool <- ~w(status.project agents.get), {name, value} <- args(tool, closed) do
        assert {:error, said} = there(ctx, tool, %{name => value})
        assert {:error, none} = there(ctx, tool, %{name => "no-such"})
        assert said == String.replace(none, "no-such", value)
      end

      # Ontic's own agents have no domain.
      assert {:ok, %{"agents" => agents}} = there(ctx, "status.agents", %{})
      refute "chief-of-staff" in Enum.map(agents, & &1["slug"])
    end
  end

  test "a project the owner opened to the link is told by its name and its lead alone", c do
    link!([:work])
    {:ok, _} = Projects.update_autonomy(:owner, c.personal.project, %{"linked_messages" => true})
    ctx = caller(c.s, :work)

    row = %{
      "slug" => "quillfeather",
      "path" => "/instances/annex/projects/quillfeather",
      "name" => "Quillfeather",
      "domain" => "personal",
      "shared" => true,
      "lead" => "quillfeather-pm"
    }

    assert {:ok, %{"projects" => [^row]}} = there(ctx, "projects.list", %{"query" => "quill"})
    project = Map.delete(row, "lead")

    assert {:ok, %{"project" => ^project, "lead" => "quillfeather-pm"} = answer} =
             there(ctx, "status.project", %{"project" => "quillfeather"})

    assert answer |> Map.keys() |> Enum.sort() == ~w(instance lead project read_at)
    assert {:ok, %{"agents" => agents}} = there(ctx, "status.agents", %{})

    assert Enum.find(agents, &(&1["slug"] == "quillfeather-pm")) ==
             %{
               "slug" => "quillfeather-pm",
               "name" => "Quillfeather PM",
               "kind" => "chat",
               "project" => "quillfeather",
               "shared" => true
             }

    assert {:error, "Unknown agent quillfeather-pm."} =
             there(ctx, "agents.get", %{"agent" => "quillfeather-pm"})
  end

  test "a login of the other domain is not named", c do
    link!([:personal])
    agent = c.personal.agent

    {:ok, _} =
      Agents.update(
        {:system, :test},
        agent,
        %{profile: "work", tools: ["projects.list", "local.mail.read"], mcpd_mounts: ["mail"]},
        agent.version
      )

    ctx = caller(c.s, :personal)

    assert {:ok, %{"definition" => whole}} =
             there(ctx, "agents.get", %{"agent" => agent.slug})

    refute Map.has_key?(whole, "profile")
    assert whole["mcpd_mounts"] == []
    refute Enum.any?(whole["tools"], &String.starts_with?(&1, "local."))
    assert {:ok, %{"agents" => agents}} = there(ctx, "status.agents", %{})
    refute agents |> Enum.find(&(&1["slug"] == agent.slug)) |> Map.has_key?("profile")
  end

  test "recall with a machine reads there what it reads here, and only of the link's domain", c do
    link!([:work, :personal])

    keep = fn its, text ->
      {:ok, _} = Memory.remember(:owner, %{text: text, type: "rule", project: its && its.project})
    end

    for n <- 1..5, do: keep.(c.work, "Tarballs of batch #{n} go to the north bucket.")
    long = String.duplicate("Tarballs rest here. ", 45) <> "Then they leave."
    keep.(c.work, long)
    keep.(c.personal, "Tarballs of the garden go to the shed.")
    ask = %{"question" => "Where do tarballs go?", "project" => "oakfield"}
    bare = &String.replace(&1, ~r/ \[\[f-\w+\]\]/, "")

    ctx = caller(c.s, :work)
    refute Map.has_key?(ask, "instance")
    assert {:ok, %{"sentences" => here}} = here(ctx, "recall", Map.put(ask, "limit", 30))

    assert {:ok, %{"sentences" => there} = answer} =
             there(ctx, "recall", Map.put(ask, "limit", 30))

    assert length(there) >= 5
    assert there == Enum.map(here, bare)
    assert %{"instance" => "annex"} = answer
    refute Map.has_key?(answer, "more")

    # It says when there is more, and what does not fit.
    assert {:ok, %{"sentences" => [_, _], "more" => true}} =
             there(ctx, "recall", Map.put(ask, "limit", 2))

    assert {:ok, %{"sentences" => [], "note" => "Nothing is remembered" <> _}} =
             there(ctx, "recall", %{"question" => "Who paints zeppelins?"})

    # Every project there, when none is named.
    everywhere = Map.delete(ask, "project")
    {:ok, %{"sentences" => all}} = there(caller(c.s, :personal), "recall", everywhere)
    assert Enum.any?(all, &(&1 =~ "shed")) and Enum.any?(all, &(&1 =~ "north"))
    {:ok, %{"sentences" => work}} = there(ctx, "recall", everywhere)
    refute Enum.any?(work, &(&1 =~ "shed"))

    link!([:personal])
    {:ok, %{"sentences" => [only]}} = there(caller(c.s, :personal), "recall", everywhere)
    assert only =~ "shed"

    # A closed project reads as none, and the ask of an eval stays here.
    assert there(caller(c.s, :personal), "recall", ask) == {:error, "Unknown project oakfield."}
    eval = put_in(ctx.session.kind, :eval)
    assert {:ok, said} = Tools.Memory.call("recall", Map.put(ask, "instance", "annex"), eval)
    refute Map.has_key?(said, "instance")
  end

  test "tickets there read as here, and a board of the other domain as none", c do
    dir = Ontic.TestTmp.dir!("boards-there")
    [oak, quill] = for name <- ~w(oak quill), do: Ontic.TestTmp.board!(Path.join(dir, name))
    Ontic.ToolsHelpers.put_env(Ontic.Bw, boards: [{oak, :work}, quill], impl: Board)
    link!([:work, :personal])

    asks = [
      {"bw.list", %{}},
      {"bw.list", %{"board" => oak, "all" => true, "limit" => 5}},
      {"bw.show", %{"board" => oak, "id" => "oak-1"}},
      {"bw.history", %{"board" => oak, "id" => "oak-1", "limit" => 3}}
    ]

    for domain <- [:work, :personal], {tool, args} <- asks do
      ctx = caller(c.s, domain)
      assert {:ok, here} = here(ctx, tool, args)
      assert {:ok, there} = there(ctx, tool, args)
      assert Map.drop(there, ~w(instance read_at)) == here
      assert there["instance"] == "annex"
    end

    # It finds the board that has the ticket.
    assert {:ok, %{"ticket" => %{"title" => "Sharpen quill"}}} =
             there(caller(c.s, :personal), "bw.show", %{"id" => "quill-1"})

    for {only, seen, closed} <- [{:work, oak, quill}, {:personal, quill, oak}] do
      link!([only])
      ctx = caller(c.s, only)
      assert {:ok, %{"boards" => [^seen]}} = there(ctx, "bw.list", %{})
      name = Path.basename(closed)

      for {tool, key, value, extra} <- [
            {"bw.list", "board", closed, %{}},
            {"bw.show", "id", name <> "-1", %{}},
            {"bw.show", "board", closed, %{"id" => name <> "-1"}},
            {"bw.history", "id", name <> "-1", %{}}
          ] do
        assert {:error, said} = there(ctx, tool, Map.put(extra, key, value))
        assert {:error, none} = there(ctx, tool, Map.put(extra, key, "no-such"))
        assert said == String.replace(none, "no-such", value)
      end
    end
  end

  test "a board there that cannot be read is not taken for one without the ticket", c do
    dir = Ontic.TestTmp.dir!("boards-stuck")
    [oak, stuck] = for name <- ~w(oak stuck), do: Ontic.TestTmp.board!(Path.join(dir, name))
    Ontic.ToolsHelpers.put_env(Ontic.Bw, boards: [{stuck, :work}, {oak, :work}], impl: Board)
    ctx = caller(c.s, :work)

    link!([:work, :personal])
    assert {:ok, %{"ticket" => %{"id" => "oak-1"}}} = there(ctx, "bw.show", %{"id" => "oak-1"})

    assert {:error, "You can read no ticket" <> _} =
             there(ctx, "bw.show", %{"id" => "elm-1", "board" => oak})

    for tool <- ~w(bw.show bw.history), args <- [%{}, %{"board" => stuck}] do
      assert {:error, said} = there(ctx, tool, Map.put(args, "id", "elm-1"))
      assert said =~ "elm-1 may exist. bw did not finish within 10 ms."
      assert said =~ stuck
    end

    assert {:error, "You can read no ticket" <> _} = there(ctx, "bw.show", %{"id" => "two words"})

    # A link for one domain gets no path and none of bw's words.
    link!([:work])
    assert {:error, said} = there(ctx, "bw.show", %{"id" => "elm-1"})
    assert said =~ "could not be read, so ticket elm-1 may exist"
    refute said =~ dir
    refute said =~ "bw did"

    # A board of the other domain that cannot be read gives no hint.
    Ontic.ToolsHelpers.put_env(Ontic.Bw, boards: [stuck, {oak, :work}], impl: Board)
    assert {:error, "You can read no ticket" <> _} = there(ctx, "bw.show", %{"id" => "elm-1"})
  end

  test "an older Ontic there and a machine that may not be asked answer in words", c do
    link!([:work])
    pm = caller(c.s, :work)

    # A tool that is not on the list has no route there.
    {:ok, peer} = AgentRpc.peer("annex")
    from = %{agent: "bridge-pm", session_id: Ecto.UUID.generate()}
    older = {:error, "annex runs an Ontic without that request yet. Update it there."}
    assert AgentRpc.request(peer, :work, :get, "/tools/projects.create", %{}, from) == older

    Req.Test.stub(Ontic.Req, &Plug.Conn.send_resp(&1, 404, ""))

    for tool <- @tools do
      assert there(pm, tool, args(tool, c.work)) == older
    end

    link!([:personal])
    assert {:error, "annex holds only personal projects" <> _} = there(pm, "projects.list", %{})
  end
end
