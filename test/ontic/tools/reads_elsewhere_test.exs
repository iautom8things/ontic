defmodule Ontic.Tools.ReadsElsewhereTest do
  # What agents' tools read on a linked machine (ontic.tools.reads_elsewhere). The other machine
  # is this one: each request goes to its own agent endpoint, so a test can hold the answer over
  # the link against the one here.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :tools
  @moduletag spec: "ontic.tools.reads_elsewhere"

  import Ontic.ToolsHelpers, only: [session!: 2, ctx: 1]

  alias Ontic.{Agents, CommandRoutines, Domains, FleetStub, Flows, HostCatalog, Instances}
  alias Ontic.{Memory, Projects}
  alias Ontic.{PrWatcher, Repo, Schedules, ThreadGroups, Threads, Tools, Watches}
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

  defmodule KeyFinder do
    # Finds a made-up key that runs from BEGIN to END, over more than one line.
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      case String.split(text, ~r/BEGIN.*END/s, include_captures: true) do
        [before, key, _rest] ->
          span = %{kind: "key", start: String.length(before), length: String.length(key)}
          {:found, [span]}

        _none ->
          :clean
      end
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

    %{ctx | version: %{ctx.version | tools: ["agents.get", "logs.*" | ctx.version.tools]}}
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

      # The pages of a project lead there from here, and an agent has one only at home. Its Host
      # is told only at home too.
      plain = &(&1 |> Map.drop(~w(instance read_at linked left_out)) |> without_paths())

      here =
        if tool == "agents.get", do: pop_in(here["definition"]["host"]) |> elem(1), else: here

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

  test "the Host of an agent is not named, since it can be a third machine", c do
    link!([:work, :personal])
    agent = c.personal.agent
    {:ok, _} = Agents.update(:owner, agent, %{default_instance: "attic"}, agent.version)

    assert {:ok, %{"definition" => whole, "left_out" => ["host"]}} =
             there(caller(c.s, :personal), "agents.get", %{"agent" => agent.slug})

    refute Map.has_key?(whole, "host")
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

  # What runs for a world's PM: a PR watch, a flow, a timer, a prompt and a command.
  defp busy!(%{name: name, project: project, agent: agent}, domain) do
    later = DateTime.add(DateTime.utc_now(), 3600)
    at = DateTime.utc_now()

    pr =
      Repo.insert!(%PrWatcher.Watch{
        repo_slug: "northwind/" <> String.downcase(name),
        pr_number: 7,
        domain: domain,
        target_kind: :agent,
        target_ref: agent.id,
        status: :active,
        checks_state: :failure,
        details: %{
          "checks" => [
            %{
              "name" => name <> " lint",
              "state" => "failure",
              "url" => "https://github.com/n/w/1"
            }
          ]
        },
        last_checked_at: at,
        next_check_at: later,
        expires_at: later
      })

    {:ok, flow} =
      Flows.start_run(%{
        title: name <> " audit",
        mode: :sequential,
        domain: domain,
        project_id: project.id,
        steps: [%{name: "read", prompt: "Read it."}]
      })

    timer =
      Repo.insert!(%Watches.Watch{
        kind: :interval,
        status: :active,
        domain: domain,
        target_type: :agent,
        target_id: agent.id,
        project_id: project.id,
        label: name <> " deploy",
        prompt: "The words of the prompt.",
        interval_seconds: 3600,
        next_run_at: later
      })

    {:ok, prompt} =
      Schedules.create(%{
        "name" => name <> " brief",
        "prompt" => "The words of the prompt.",
        "agent_id" => agent.id,
        "cron" => "30 8 * * 1-5"
      })

    {:ok, command} =
      CommandRoutines.create(%{
        "name" => name <> " nightly",
        "script" => "make the-script",
        "cron" => "47 4 * * *",
        "domain" => to_string(domain),
        "agent_id" => agent.id
      })

    run =
      Repo.insert!(%CommandRoutines.Run{
        routine_id: command.id,
        trigger: "scheduled",
        name: command.name,
        script: command.script,
        folder: "~",
        time_limit_minutes: 10,
        started_at: at,
        finished_at: at,
        outcome: "ok",
        result: "All green"
      })

    %{
      pr: pr.id,
      flow: flow.id,
      timer: timer.id,
      prompt: prompt.id,
      command: command.id,
      run: run.id
    }
  end

  @kept ~w(script left_out folder environment_names instruction log_path prompt mine)

  test "what runs there reads as here, and only what is of the link's domain", c do
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    work = busy!(c.work, :work)
    personal = busy!(c.personal, :personal)

    asks = fn its ->
      [
        {"pr.status", %{"number" => 7}},
        {"flows.status", %{"run_id" => its.flow}},
        {"flows.status", %{"status" => "all"}},
        {"watches.list", %{}},
        {"routines.list", %{}},
        {"routines.read", %{"routine_id" => its.command}},
        {"routines.read", %{"run_id" => its.run}}
      ]
    end

    link!([:work, :personal])

    for domain <- [:work, :personal],
        {tool, args} <- asks.(if(domain == :work, do: work, else: personal)) do
      ctx = caller(c.s, domain)
      assert {:ok, here} = here(ctx, tool, args)
      assert {:ok, there} = there(ctx, tool, args)
      assert %{"instance" => "annex"} = there
      assert there |> Map.drop(~w(instance read_at)) |> without(@kept) == without(here, @kept)
      refute inspect(there, printable_limit: :infinity) =~ ~r/words of the prompt|the-script/
    end

    assert {:ok, %{"prs" => [%{"failing_checks" => [%{"name" => "Oakfield lint"}]}]}} =
             there(caller(c.s, :work), "pr.status", %{"repo" => "northwind/oakfield"})

    for {only, seen, its, closed, hidden} <- [
          {:work, c.work, work, c.personal, personal},
          {:personal, c.personal, personal, c.work, work}
        ] do
      link!([only])
      ctx = caller(c.s, only)

      for {tool, args} <- asks.(its) do
        assert {:ok, answer} = there(ctx, tool, args)
        said = inspect(answer, limit: :infinity, printable_limit: :infinity)
        assert said =~ ~r/#{seen.name}/i
        refute said =~ ~r/#{closed.name}/i
      end

      for {tool, key, id} <- [
            {"flows.status", "run_id", hidden.flow},
            {"routines.read", "routine_id", hidden.command},
            {"routines.read", "routine_id", hidden.prompt},
            {"routines.read", "run_id", hidden.run}
          ] do
        none = Ecto.UUID.generate()
        assert {:error, said} = there(ctx, tool, %{key => id})
        assert {:error, nothing} = there(ctx, tool, %{key => none})
        assert said == String.replace(nothing, none, id)
      end
    end
  end

  defp without(%{} = map, keys) do
    for {key, value} <- map, key not in keys, into: %{}, do: {key, without(value, keys)}
  end

  defp without(rows, keys) when is_list(rows), do: Enum.map(rows, &without(&1, keys))
  defp without(value, _keys), do: value

  test "the health there reads as here, and over a link for one domain without its reasons", c do
    HostCatalog.put_for_test(%{
      mounts: [
        %{name: "calendar", profiles: ["claude-personal"]},
        %{name: "tracker", profiles: ["claude-work"]}
      ]
    })

    link!([:work, :personal])

    for {domain, mounts} <- [work: ~w(tracker), personal: ~w(calendar tracker)] do
      ctx = caller(c.s, domain)
      assert {:ok, here} = here(ctx, "status.machine", %{})
      assert {:ok, there} = there(ctx, "status.machine", %{})
      assert there["runs"] == here["runs"]
      assert there["health"] |> Map.keys() == here["health"] |> Map.keys()
      assert Enum.map(there["mcpd"]["mounts"], & &1["name"]) == mounts
      assert "bw.list" in there["reads"]
    end

    for {only, mount} <- [work: "tracker", personal: "calendar"] do
      link!([only])
      assert {:ok, there} = there(caller(c.s, only), "status.machine", %{})
      assert Enum.map(there["mcpd"]["mounts"], & &1["name"]) == [mount]
      assert there["health"]["database"] == "ok"
      for {_field, value} <- there["health"], is_binary(value), do: refute(value =~ ":")
    end
  end

  test "a log there comes without its secrets, and only to who reads both domains", c do
    Ontic.ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    dir = Ontic.TestTmp.own_root!(:logs)
    name = "there.log"

    File.write!(
      Path.join(dir, name),
      "09:10:00.000 [error] boom\n09:11:00.000 [info] sent ghp_ away\n"
    )

    asks = [{"logs.files", %{}}, {"logs.read", %{"file" => name, "limit" => 5}}]
    link!([:work, :personal])
    ctx = caller(c.s, :personal)
    assert {:ok, %{"files" => files}} = there(ctx, "logs.files", %{})
    assert name in Enum.map(files, & &1["name"])

    assert {:ok, %{"entries" => [%{"text" => boom}, %{"text" => sent}], "matched" => 2}} =
             there(ctx, "logs.read", %{"file" => name, "limit" => 5})

    assert boom == "09:10:00.000 [error] boom"
    assert sent == "09:11:00.000 [info] sent [redacted] away"

    assert {:ok, %{"entries" => [%{"text" => ^boom}]}} =
             there(ctx, "logs.read", %{"file" => name, "pattern" => "error"})

    assert {:error, _refused} = there(ctx, "logs.read", %{"file" => "../" <> name})

    # A secret that runs over more than one entry is taken out of each.
    Ontic.ToolsHelpers.use_secrets(impl: KeyFinder)

    File.write!(
      Path.join(dir, name),
      "09:12:00.000 café\n09:13:00.000 a BEGIN k\n09:14:00.000 k END b\n"
    )

    assert {:ok, %{"entries" => entries}} = there(ctx, "logs.read", %{"file" => name})

    assert Enum.map(entries, & &1["text"]) ==
             ["09:12:00.000 café", "09:13:00.000 a [redacted]", "[redacted] b"]

    # A login token, whole, and cut short at either form's end. No scanner knows these.
    Ontic.ToolsHelpers.clean_secrets(%{})
    login = :crypto.strong_rand_bytes(32)
    id = "users_sessions:" <> Base.url_encode64(login)
    bytes = inspect(login, limit: :infinity)

    File.write!(Path.join(dir, name), """
    09:15:00.000 #{inspect(%{"user_token" => login, "live_socket_id" => id}, limit: :infinity)}
    09:16:00.000 #{inspect(login, limit: 20)} and #{String.slice(bytes, 0, 60)}
    09:17:00.000 #{String.slice(id, 0, 40)}
    """)

    assert {:ok, %{"entries" => entries}} = there(ctx, "logs.read", %{"file" => name})

    assert [whole, "09:16:00.000 [redacted] and [redacted]" <> _, cut] =
             Enum.map(entries, & &1["text"])

    assert whole =~ ~s("user_token" => [redacted])
    assert whole =~ ~s("live_socket_id" => "users_sessions:[redacted]")
    assert cut == "09:17:00.000 users_sessions:[redacted]"

    # Nothing goes out that could not be checked.
    Ontic.ToolsHelpers.unfinished_secrets()

    assert {:error, "The log could not be checked" <> _} =
             there(ctx, "logs.read", %{"file" => name})

    refusals =
      for {domains, domain} <- [
            {[:work, :personal], :work},
            {[:work], :work},
            {[:personal], :personal}
          ],
          {tool, args} <- asks do
        link!(domains)
        assert {:error, why} = there(caller(c.s, domain), tool, args)
        why
      end

    assert ["A log tells of work and personal things alike" <> _] = Enum.uniq(refusals)
  end

  test "changes and shared documents there read as here, and nothing of the other domain", c do
    writer = fn its ->
      its.agent |> session!(%{project_id: its.project.id}) |> ctx()
    end

    for {its, words} <- [{c.work, "Oak plan"}, {c.personal, "Quill plan"}] do
      name = String.downcase(its.name) <> ".md"
      {:ok, _} = Ontic.Shared.write(its.project, name, words, writer.(its))

      {:ok, _} =
        Projects.update(writer.(its).actor, its.project, %{description: its.name <> " news"})
    end

    link!([:work, :personal])

    for domain <- [:work, :personal] do
      ctx = caller(c.s, domain)
      its = c[domain]
      assert {:ok, %{"files" => [here]}} = here(ctx, "shared.list", %{"project" => its.slug})
      assert {:ok, %{"files" => [there]}} = there(ctx, "shared.list", %{"project" => its.slug})
      assert there == Map.delete(here, "path")
      assert there["written_by"] == its.agent.name

      since = %{"since" => DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()}
      assert {:ok, here} = here(ctx, "status.since", since)
      assert {:ok, there} = there(ctx, "status.since", since)
      assert there["changes"] == here["changes"]
      assert there["total"] == here["total"]
    end

    for {only, seen, closed} <- [{:work, c.work, c.personal}, {:personal, c.personal, c.work}] do
      link!([only])
      ctx = caller(c.s, only)
      assert {:ok, %{"changes" => [_ | _]} = answer} = there(ctx, "status.since", %{})
      said = inspect(answer, limit: :infinity, printable_limit: :infinity)
      assert said =~ ~r/#{seen.name}/i
      refute said =~ ~r/#{closed.name}/i
      assert {:ok, %{"files" => [_]}} = there(ctx, "shared.list", %{"project" => seen.slug})
      assert {:error, said} = there(ctx, "shared.list", %{"project" => closed.slug})
      assert {:error, none} = there(ctx, "shared.list", %{"project" => "no-such"})
      assert said == String.replace(none, "no-such", closed.slug)
    end
  end

  @tag spec: "ontic.tools.status_threads"
  test "a thread there names its group there and the one it is in here", c do
    {:ok, thread} = Threads.create(c.work.project, %{title: "Retry plan"}, by: :owner)
    {:ok, _} = ThreadGroups.create("Theirs", [{:thread, thread.id}])
    link!([:work, :personal])
    ask = fn -> there(caller(c.s, :work), "status.threads", %{"q" => "Retry plan"}) end
    assert {:ok, %{"threads" => [%{"group" => "Theirs"} = row]}} = ask.()
    refute Map.has_key?(row, "group_here")

    {:ok, _} = ThreadGroups.create("Mine", [{:peer, "annex", "thread:" <> thread.id}])

    assert {:ok, %{"threads" => [%{"group" => "Theirs", "group_here" => "Mine"}]}} = ask.()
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
