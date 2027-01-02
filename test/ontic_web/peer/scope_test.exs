defmodule OnticWeb.Peer.ScopeTest.LaterRouter do
  # A route that somebody adds and gives no rule.
  use Phoenix.Router, helpers: false
  get "/peer/v1/operator/later", OnticWeb.HealthController, :show
end

defmodule OnticWeb.Peer.ScopeTest do
  # A link for one domain reaches only that domain, on every operator route. Both projects here
  # run on the same work login, since a thing is its project's before it is its login's.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.one_domain_link"

  import Ontic.ToolsHelpers, only: [put_env: 2, session!: 2]

  alias Ontic.{Agents, Attachments, Domains, FleetStub, Holds, Ledger, Ontology, Pending}
  alias Ontic.{Projects, Repo, Threads}
  alias Ontic.Tools.Status
  alias Ontic.UpdaterStub
  alias Ontic.Updates.Everywhere
  alias Ontic.Holds.Hold
  alias Ontic.PrWatcher.Watch
  alias Ontic.Workers.Worker
  alias OnticWeb.AgentRouter
  alias OnticWeb.Peer.Scope
  alias OnticWeb.Peer.ScopeTest.LaterRouter
  alias OnticWeb.ThreadLive.Remote

  @looked_up [
    :all,
    :card_asks,
    :draft_text,
    :thread,
    :worker,
    :session,
    :file,
    :approval,
    :start,
    :watch,
    :update,
    :machine
  ]

  setup do
    FleetStub.use_stub!()
    key = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    FleetStub.write_key!("annex", key)
    Process.put(:link_key, key)
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    {:ok, work: world!("Oakfield", :work), personal: world!("Quillfeather", :personal)}
  end

  # A project with one of everything, all of it on the work login.
  defp world!(name, domain) do
    slug = String.downcase(name)
    repo = "owner/#{slug}"

    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: slug, domain: domain, repo_key: repo})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    login = %{harness: :claude, profile: "work"}
    {:ok, thread} = Threads.create(project, Map.put(login, :title, name <> " plan"), by: :owner)
    thread = thread |> Ecto.Changeset.change(login) |> Repo.update!()

    session = session!(agent, %{domain: :work})

    helper =
      session!(agent, %{
        domain: :work,
        kind: :helper,
        parent_session_id: session.id,
        project_id: nil
      })

    worker =
      insert!(%Worker{
        ticket_ref: slug <> "-7",
        ticket_id: slug <> "-7",
        title: name <> " work",
        project_id: project.id,
        domain: :work,
        board: "/tmp/" <> slug,
        repo: "/tmp/" <> slug,
        queued_at: DateTime.utc_now(),
        status: :started
      })

    n = System.unique_integer([:positive]) + 900_000

    hold =
      insert!(%Hold{
        n: n,
        ref: Hold.ref(n),
        kind: :tool,
        tool: "Bash",
        target: "rm -rf #{slug}",
        payload: %{"command" => "rm -rf #{slug}"},
        status: :pending,
        agent_id: agent.id,
        session_id: session.id
      })

    %{
      project: project,
      agent: agent,
      thread: thread,
      session: session,
      helper: helper,
      worker: worker,
      hold: hold
    }
  end

  defp insert!(row), do: write!(fn -> Repo.insert!(row) end)

  defp change!(row, fields),
    do: write!(fn -> Repo.update!(Ecto.Changeset.change(row, fields)) end)

  defp write!(run) do
    {:ok, {_change, row}} =
      Ledger.transact({:system, :test}, "A fixture", fn _change -> {:ok, run.()} end)

    row
  end

  defp allow!(domains, more \\ %{}) do
    path = Ontic.Instances.peers_path()
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([Map.merge(entry, more)]))
    File.chmod!(path, 0o600)
  end

  defp call(method, path, params \\ %{}) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> Process.get(:link_key))
    |> dispatch(OnticWeb.AgentEndpoint, method, path, params)
  end

  # Every operator route of the router, as {method, path, controller, action}.
  defp routes do
    for %{verb: verb, path: "/peer/v1" <> rest = path, plug: plug, plug_opts: action} <-
          Phoenix.Router.routes(AgentRouter),
        not String.starts_with?(rest, "/agent/"),
        do: {verb, path, plug, action}
  end

  # What a call of a route with `rule` names in `world`: its path's parts and its parameters.
  defp named(:thread, w),
    do:
      {%{
         "slug" => w.thread.id,
         "id" => "c-1",
         "ref" => w.hold.ref,
         "member" => "c-2",
         "key" => "n-1",
         "act" => "settle",
         "seq" => "1",
         "ref" => "f-aaaa111",
         "run" => "run-1",
         "index" => "1",
         "n" => "0",
         "message_id" => "m-1"
       }, %{}}

  defp named(:worker, w) do
    ref = %{"ticket_ref" => w.worker.ticket_ref}
    {ref, ref}
  end

  defp named(:session, w), do: {%{"id" => w.session.id}, %{}}
  defp named(:file, w), do: {%{"id" => "work-#{w.thread.id}-one.png"}, %{}}

  defp named(rule, world) when rule in [:card_asks, :draft_text], do: named(:approval, world)

  defp named(:approval, w),
    do: {%{"kind" => "tool_hold", "id" => "hold-" <> w.hold.ref}, %{"decision" => "deny"}}

  defp named(:start, w), do: {%{}, %{"prompt" => "Fix it", "project" => w.project.slug}}

  defp named(:watch, w),
    do:
      {%{},
       %{"target_kind" => "thread", "target_ref" => w.thread.id, "repo" => "a/b", "number" => 1}}

  defp named(:update, _w), do: {%{}, %{"ask" => "check"}}
  defp named(rule, _w) when rule in [:machine, :all], do: {%{}, %{}}

  defp fill(path, parts), do: Regex.replace(~r/:(\w+)/, path, fn _all, part -> parts[part] end)

  # The plug alone, so nothing that passes runs.
  defp passes?(domains, method, path, params) do
    conn =
      method
      |> build_conn(path, params)
      |> Plug.Conn.assign(:peer_name, "annex")
      |> Plug.Conn.assign(:peer_domains, domains)
      |> Plug.Conn.put_private(:phoenix_router, AgentRouter)

    %{path_params: parts} = Phoenix.Router.route_info(AgentRouter, conn.method, path, "")
    params = conn |> Plug.Conn.fetch_query_params() |> Map.fetch!(:params) |> Map.merge(parts)
    not Scope.call(%{conn | params: params}, []).halted
  end

  test "every operator route goes through the check and has a rule" do
    assert length(routes()) > 40

    for {verb, path, plug, action} <- routes() do
      method = verb |> to_string() |> String.upcase()
      %{pipe_through: pipes} = Phoenix.Router.route_info(AgentRouter, method, path, "")
      assert :peer_operator in pipes, "#{path} is open"

      assert Scope.rule(plug, action) in ([:open, :narrowed, :snapshot] ++ @looked_up),
             "#{verb} #{path} has no rule in OnticWeb.Peer.Scope"
    end
  end

  test "a route without a rule answers no link" do
    conn =
      :get
      |> build_conn("/peer/v1/operator/later")
      |> Plug.Conn.put_private(:phoenix_router, LaterRouter)

    ask = fn domains -> conn |> Plug.Conn.assign(:peer_domains, domains) |> Scope.call([]) end
    assert %{halted: true, status: 403} = ask.([:work])
    assert %{halted: true, status: 403} = ask.([:work, :personal])
  end

  test "a path is checked as the router reads it" do
    allow!(["work", "personal"], %{whole_machine: false})
    answer = call(:post, "/peer/v1/operator/%75pdates", %{"ask" => "nothing"})

    assert json_response(answer, 403)["error"] ==
             "Approve updates on #{Ontic.Instances.name()}."
  end

  test "each route that names a thing refuses the other domain's, and says nothing of it", c do
    allow!(["work"])

    for {verb, path, plug, action} <- routes(),
        rule = Scope.rule(plug, action),
        rule in @looked_up do
      {parts, params} = named(rule, c.personal)
      answer = call(verb, fill(path, parts), params)
      assert answer.status in [403, 404, 410], "#{verb} #{path} answered #{answer.status}"
      refute String.downcase(answer.resp_body) =~ "quillfeather"
    end

    assert Repo.get(Hold, c.personal.hold.id).status == :pending
    assert Repo.get(Worker, c.personal.worker.id).status == :started
  end

  test "it passes its own domain's, and a link with both domains passes all", c do
    for {verb, path, plug, action} <- routes(),
        rule = Scope.rule(plug, action),
        rule in (@looked_up -- [:start]) do
      for {world, domains, passes?} <- [
            {c.work, [:work], rule not in [:update, :machine, :all]},
            {c.work, [:personal], false},
            {c.personal, [:personal], rule not in [:update, :machine, :all]},
            {c.personal, [:work, :personal], true}
          ] do
        {parts, params} = named(rule, world)
        allow!(domains)

        assert passes?(domains, verb, fill(path, parts), params) == passes?,
               "#{verb} #{path} for #{inspect(domains)}"
      end
    end
  end

  describe "updates" do
    # A machine for work alone, with no board and no login on disk. The seeds hold only work.
    defp work_machine! do
      put_env(Ontic.Instances.Config, domains: [:work], enabled_harnesses: [:claude])
      put_env(Ontic.Bw, Keyword.put(Ontic.Env.get(Ontic.Bw, []), :boards, []))
      root = Ontic.TestTmp.dir!("profiles")
      put_env(Ontic.Runtime.Profiles, root: root, check_installed: true)
    end

    # A word the updater does not know. The controller answers it 422 once the link let it through.
    defp update! do
      answer = call(:post, "/peer/v1/operator/updates", %{"ask" => "nothing"})
      snapshot = call(:get, "/peer/v1/snapshot") |> json_response(200)

      {answer.status, Jason.decode!(answer.resp_body)["error"],
       snapshot["capabilities"]["updates"]}
    end

    @tag spec: "ontic.access.req.manages_machine"
    test "a link that manages the machine runs them, whatever the machine holds" do
      words = "Approve updates on #{Ontic.Instances.name()}."
      check = "/peer/v1/operator/machine/check"

      for domain <- ["work", "personal"] do
        allow!([domain])
        assert update!() == {403, words, false}
        refute passes?([String.to_atom(domain)], :post, check, %{})

        allow!([domain], %{whole_machine: true})
        assert {422, _, true} = update!()
        assert passes?([String.to_atom(domain)], :post, check, %{})
      end

      allow!(["work", "personal"])
      assert {422, _, true} = update!()
      allow!(["work", "personal"], %{whole_machine: false})
      assert {403, _, false} = update!()
    end

    # What the first start with the flag gives a link, and what lists with both domains ask.
    @tag spec: "ontic.access.req.manages_machine"
    test "a link for one domain sees all of a machine until it holds a thing of the other", c do
      work_machine!()
      all? = fn -> Scope.sees_all?([:work]) end
      refute all?.()
      change!(c.personal.project, domain: :work)
      assert all?.()
      refute Scope.sees_all?([:personal])

      worker = change!(c.personal.worker, project_id: nil, domain: :personal)
      refute all?.()
      change!(worker, domain: :work)

      board = Path.join(Ontic.TestTmp.dir!("boards"), "quillfeather")
      Ontic.TestTmp.board!(board)
      boards = Ontic.Env.get(Ontic.Bw, [])
      put_env(Ontic.Bw, Keyword.put(boards, :boards, [{board, :personal}]))
      refute all?.()
      put_env(Ontic.Bw, boards)
      assert all?.()

      # A login marked personal is installed.
      profiles = Ontic.Env.get(Ontic.Runtime.Profiles, [])
      put_env(Ontic.Runtime.Profiles, check_installed: false)
      refute all?.()
      put_env(Ontic.Runtime.Profiles, profiles)
      assert all?.()

      # A saved board whose folder is gone, so no list of boards has it.
      insert!(%Ontic.Bw.Board{path: board <> "-gone", domain: :personal})
      assert Ontic.Bw.boards({:domain, :personal}) == []
      refute all?.()
    end

    @tag spec: "ontic.web.shell.req.update_everywhere"
    test "the owner's one tap for all machines passes over every link, and nothing else does" do
      dir = UpdaterStub.install!(UpdaterStub.approval())
      assert Ontic.RuntimeCase.eventually(fn -> Ontic.Updates.Machine.status() != nil end)
      UpdaterStub.everywhere!()
      allow!(["work"])
      path = "/peer/v1/operator/updates"
      %{commit: commit, files: files} = UpdaterStub.approval().waiting
      change = %{"commit" => commit, "files" => files}
      tap = %{"ask" => "update", "version" => "0.2.51", "changes" => [change]}

      key = Process.get(:link_key)
      FleetStub.write_key!("annex", "work-key", :agent_work)
      Process.put(:link_key, "work-key")
      assert call(:post, path, tap).status == 403
      Process.put(:link_key, key)

      for ask <- ~w(now restart check back approve pause resume on) do
        params = %{"ask" => ask, "commit" => commit}
        assert call(:post, path, params).status == 403, ask
      end

      # Release files that the owner did not see stay with the owner of this machine.
      other = %{
        tap
        | "changes" => [%{change | "files" => ["bin/other"], "commit" => flip(commit)}]
      }

      assert call(:post, path, other).status == 200
      assert Ontic.RuntimeCase.eventually(fn -> Everywhere.here()["stage"] == "asks" end)
      assert UpdaterStub.asked(dir) == []

      assert call(:post, path, %{tap | "changes" => "all"}).status == 422
      answer = call(:post, path, tap) |> json_response(200)
      assert %{"agents" => nil, "everywhere" => %{"version" => "0.2.51"}} = answer

      assert Ontic.RuntimeCase.eventually(fn ->
               UpdaterStub.asked(dir) == ["approve " <> commit]
             end)
    end

    defp flip(commit), do: String.replace(commit, "a", "e")
  end

  test "a thread is read by its project, whoever it belongs to", c do
    path = &"/peer/v1/operator/threads/#{&1}"

    for {world, mine, other} <- [{c.work, :work, :personal}, {c.personal, :personal, :work}],
        slug <- [world.agent.slug, world.thread.id, world.helper.id] do
      assert passes?([mine], :get, path.(slug), %{})
      refute passes?([other], :get, path.(slug), %{})
    end

    # Ontic's own agents have no domain.
    refute passes?([:work], :get, path.("chief-of-staff"), %{})
    assert passes?([:work, :personal], :get, path.("chief-of-staff"), %{})
  end

  test "a worker's file is found by its ticket", c do
    file = fn world ->
      {login, id} =
        Attachments.scope(%{kind: :worker, domain: :work, ticket_ref: world.worker.ticket_ref})

      "/peer/v1/operator/files/#{login}-#{id}-one.png"
    end

    assert passes?([:work], :get, file.(c.work), %{})
    refute passes?([:work], :get, file.(c.personal), %{})
  end

  test "the snapshot names nothing of the other domain and nothing without one", c do
    boards =
      for {name, domain} <- [{"oakfield", :work}, {"quillfeather", :personal}] do
        path = Path.join(Ontic.TestTmp.dir!("boards"), name)
        Ontic.TestTmp.board!(path)
        {path, domain}
      end

    put_env(Ontic.Bw, Keyword.put(Ontic.Env.get(Ontic.Bw, []), :boards, boards))

    # A pull request of a work repository that wakes a personal thread.
    insert!(%Watch{
      repo_slug: "owner/shared",
      pr_number: 7,
      domain: :work,
      target_kind: :thread,
      target_ref: c.personal.thread.id,
      expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
    })

    allow!(["work"])
    text = call(:get, "/peer/v1/snapshot").resp_body
    refute String.downcase(text) =~ "quillfeather"
    snapshot = Jason.decode!(text)

    for list <- ~w(agents workers waiting leads) do
      assert snapshot[list] != [], "no #{list}"
      assert Enum.all?(snapshot[list], &(&1["domain"] == "work")), list
    end

    assert snapshot["pr_watches"] == []

    assert snapshot["truncated"] == %{
             "workers" => 0,
             "agents" => 0,
             "pr_watches" => 0,
             "flows" => 0
           }

    allow!(["work", "personal"])
    snapshot = call(:get, "/peer/v1/snapshot") |> json_response(200)
    assert length(snapshot["pr_watches"]) == 1
    assert "chief-of-staff" in Enum.map(snapshot["agents"], & &1["slug"])

    for list <- ~w(agents workers waiting leads) do
      assert String.downcase(Jason.encode!(snapshot[list])) =~ "quillfeather"
    end
  end

  test "a pull request whose owner is gone goes by the domain of its repository" do
    [work, personal] =
      for domain <- [:work, :personal] do
        for {kind, number} <- [agent: 1, thread: 2, worker: 3] do
          insert!(%Watch{
            repo_slug: "owner/#{domain}",
            pr_number: number,
            domain: domain,
            target_kind: kind,
            target_ref: Ecto.UUID.generate(),
            expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
          })
        end
      end

    for {domain, mine, others} <- [{"work", work, personal}, {"personal", personal, work}] do
      allow!([domain])
      rows = json_response(call(:get, "/peer/v1/snapshot"), 200)["pr_watches"]
      assert Enum.map(rows, & &1["id"]) == Enum.map(mine, & &1.id)
      assert Enum.all?(rows, & &1["target_gone"])

      stop = &call(:post, "/peer/v1/operator/pr_watches/stop", %{"watch_id" => hd(&1).id}).status
      assert stop.(others) == 403
      assert stop.(mine) == 200
    end
  end

  test "what was said is found by its project, with no count of the rest", c do
    stamp = DateTime.to_iso8601(DateTime.utc_now())

    for world <- [c.work, c.personal] do
      said = Ontic.ClaudeTranscript.said("m-1", "The wombat in #{world.project.name}.", stamp)
      {id, pointer} = Ontic.ClaudeTranscript.write!([said])
      session!(world.agent, %{harness_session_id: id, pointer: pointer, domain: :work})
    end

    find = fn domains ->
      allow!(domains)
      call(:get, "/peer/v1/messages?q=wombat") |> json_response(200)
    end

    assert %{"hits" => [%{"domain" => "work", "snippet" => said}], "left" => 0} = find.(["work"])
    assert inspect(said) =~ "Oakfield"
    assert %{"hits" => [%{"domain" => "personal"}]} = find.(["personal"])
    assert %{"hits" => [_, _]} = find.(["work", "personal"])
  end

  @tag spec: "ontic.domains.req.link_logins"
  test "no thread starts on or moves to a login of the other domain", c do
    words = "This link is for Personal only. Name a personal login, or none."
    create = &call(:post, "/peer/v1/operator/threads", %{"project" => &1.project.slug})
    pick = %{"pick" => "claude:work:opus"}
    switch = &call(:post, "/peer/v1/operator/threads/#{&1.thread.id}/switch", pick)
    count = fn -> Repo.aggregate(Threads.Thread, :count) end
    before = count.()

    # A new thread takes the login of its project's agent.
    for %{project: project, agent: agent} <- [c.work, c.personal],
        do: {:ok, _} = Projects.update(:owner, project, %{lead_agent_id: agent.id})

    allow!(["personal"])
    assert c.personal |> create.() |> json_response(422) == %{"error" => words}
    assert c.personal |> switch.() |> json_response(422) == %{"error" => words}
    assert count.() == before

    for {domains, world} <- [{["work"], c.work}, {["work", "personal"], c.personal}] do
      allow!(domains)
      assert world |> create.() |> json_response(200)
      assert world |> switch.() |> json_response(200)
    end
  end

  @tag spec: "ontic.web.threads.req.linked_agent"
  test "an agent is changed from there only while nothing of the other domain runs on it", c do
    path = "/peer/v1/operator/threads/#{c.work.agent.slug}/agent"
    save = &call(:post, path, Map.merge(%{"version" => 1}, &1))
    allow!(["work"])

    json = json_response(call(:get, path), 200)
    assert json["login"] == "claude:work"
    refute Enum.any?(json["logins"], &(&1["value"] =~ "personal"))

    edit = Map.take(json, ~w(instructions login model effort permission))
    elsewhere = %{edit | "login" => "claude:personal"}
    assert %{"error" => "That login" <> _} = elsewhere |> save.() |> json_response(422)
    assert %{"saved" => 2} = %{edit | "instructions" => "Oak"} |> save.() |> json_response(200)
    assert %{"stale" => 2} = %{edit | "instructions" => "Elm"} |> save.() |> json_response(200)

    assert %{"archived" => true} = %{"archive" => true} |> save.() |> json_response(200)
    assert %{"archived" => false} = %{"archive" => false} |> save.() |> json_response(200)

    allow!(["personal"])
    assert call(:get, path).status == 403
    assert save.(%{"archive" => true}).status == 403

    # A thread of the other domain on the same agent makes it one for both.
    allow!(["work"])
    change!(c.personal.thread, %{agent_id: c.work.agent.id})
    assert call(:get, path).status == 404
    assert save.(%{"archive" => true}).status == 404
    assert Agents.get(c.work.agent.slug).archived_at == nil
    assert save.(%{edit | "instructions" => "Ash"}).status == 404
    page = json_response(call(:get, "/peer/v1/operator/threads/#{c.work.agent.slug}"), 200)
    assert page["thread"]["agent"] == nil

    allow!(["work", "personal"])
    assert %{"version" => 2, "instructions" => "Oak"} = json_response(call(:get, path), 200)
    assert Agents.current_version(Agents.get(c.work.agent.slug)).n == 2
  end

  test "who leads a project of the other domain stays as it is", c do
    allow!(["work"])
    project = c.personal.project

    for domain <- ["personal", "work"] do
      asked = %{slug: project.slug, name: project.name, domain: domain, take: true}
      assert call(:post, "/peer/v1/operator/projects/lead", asked).status == 422
    end

    assert Repo.reload!(project).lead_pin == nil
  end

  defp logins! do
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "hobbyhorse"}, :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    Ontic.HostCatalog.put_for_test(%{profiles: %{claude: ["work", "hobbyhorse"]}})
  end

  # A work thread that the owner put on the personal login.
  defp on_personal_login!(world) do
    logins!()
    world.thread |> Ecto.Changeset.change(profile: "hobbyhorse") |> Repo.update!()

    session!(world.agent, %{
      agent_id: world.thread.agent_id,
      thread_id: world.thread.id,
      profile: "hobbyhorse",
      status: :ended,
      end_reason: :quota,
      ended_at: DateTime.utc_now()
    })
  end

  defp hidden?(text), do: not (String.downcase(text) =~ ~r/hobbyhorse|quillfeather/)

  test "a thread names no login of the other domain, not even its own", c do
    logins!()
    path = "/peer/v1/operator/threads/#{c.work.thread.id}"

    read = fn domains ->
      allow!(domains)
      call(:get, path)
    end

    # On its work login: the model switch.
    assert %{"thread" => %{"switch" => %{"models" => [_ | _]}, "profile" => "work"}} =
             json_response(read.(["work"]), 200)

    assert hidden?(read.(["work"]).resp_body)
    assert read.(["work", "personal"]).resp_body =~ "claude:hobbyhorse:"

    on_personal_login!(c.work)
    answer = read.(["work"])
    assert hidden?(answer.resp_body)

    assert %{"thread" => %{"profile" => nil, "domain" => nil}, "ended" => %{"next" => next}} =
             json_response(answer, 200)

    assert next =~ "Your next message"

    assert %{"thread" => %{"profile" => "hobbyhorse", "domain" => "personal"}} =
             json_response(read.(["work", "personal"]), 200)
  end

  test "a turn that stopped goes to the link for its thread's domain, whatever login it ran on",
       c do
    quota = on_personal_login!(c.work)

    stuck =
      session!(c.personal.agent, %{
        agent_id: c.personal.thread.agent_id,
        thread_id: c.personal.thread.id,
        status: :ended,
        end_reason: :crashed,
        ended_at: DateTime.utc_now()
      })

    turns = %{"work" => "quota-" <> quota.id, "personal" => "stuck-" <> stuck.id}

    for {domain, id} <- turns do
      allow!([domain])
      snapshot = call(:get, "/peer/v1/snapshot") |> json_response(200)
      assert [id] == for(%{"id" => i} <- snapshot["waiting"], i in Map.values(turns), do: i)
    end
  end

  @tag spec: "ontic.attention.remote_quota_retry"
  test "a turn that hit its quota names its login only to a link that may see it", c do
    session = on_personal_login!(c.work)

    detail = fn ->
      allow!(["work"])
      snapshot = call(:get, "/peer/v1/snapshot") |> json_response(200)
      row = Enum.find(snapshot["waiting"], &(&1["id"] == "quota-" <> session.id))
      assert hidden?(Jason.encode!(row))
      row["detail"]
    end

    assert %{"harness" => "claude", "end_reason" => "quota"} = unnamed = detail.()
    refute is_map_key(unnamed, "profile") or is_map_key(unnamed, "domain")

    fields = [profile: "work", reset_at: ~U[2026-12-30 06:00:00.000000Z]]
    session |> Ecto.Changeset.change(fields) |> Repo.update!()

    assert %{"profile" => "work", "domain" => "work", "reset_at" => "2026-12-30T06:" <> _} =
             detail.()
  end

  test "where a thread can go on names nothing of the other domain", c do
    on_personal_login!(c.work)
    path = "/peer/v1/operator/threads/#{c.work.thread.id}"

    for act <- ["retry_list", "projects"] do
      allow!(["work"])
      answer = call(:post, "#{path}/act/#{act}")
      assert answer.status == 200 and hidden?(answer.resp_body), act
      allow!(["work", "personal"])
      refute hidden?(call(:post, "#{path}/act/#{act}").resp_body), act
    end

    allow!(["work"])
    # Retry on its row keeps the thread's own login, which this link may not use.
    retried = call(:post, "#{path}/act/retry")
    assert retried.status == 422 and hidden?(retried.resp_body)
    moved = call(:post, "#{path}/act/attach_project", %{"id" => c.personal.project.id})
    assert moved.status == 422 and hidden?(moved.resp_body)
    switched = call(:post, "#{path}/switch", %{"pick" => "claude:hobbyhorse:opus"})
    assert switched.status == 422 and hidden?(switched.resp_body)
  end

  test "a sender and a former project of the other domain go unnamed", c do
    sent = fn world ->
      sender = %{"by" => "peer", "name" => world.agent.name, "session_id" => world.session.id}
      %{"id" => "sent-1", "type" => "sent", "text" => "Hello", "sender" => sender}
    end

    names = fn focus ->
      {entries, _facts} = Remote.with_facts([sent.(c.work), sent.(c.personal)], focus)
      Enum.map(entries, & &1["sender"]["name"])
    end

    assert names.(:work) == ["Oakfield PM", "Another agent"]
    assert names.(:all) == ["Oakfield PM", "Quillfeather PM"]

    # The asking machine's own agent keeps its name there.
    allow!(["work"])
    own = %{"by" => "peer", "name" => "Bridge PM", "instance" => "annex", "session_id" => nil}
    assert Remote.sender_for(own, :work) == own
    assert %{"name" => "Another agent"} = Remote.sender_for(%{own | "instance" => "attic"}, :work)

    # It ran in the other project last, and the owner brought it back since.
    for {world, n} <- [{c.work, 0}, {c.personal, 1}] do
      session!(world.agent, %{
        agent_id: c.work.thread.agent_id,
        thread_id: c.work.thread.id,
        project_id: world.project.id,
        cwd: "/tmp/#{n}",
        status: :ended,
        started_at: DateTime.add(DateTime.utc_now(), n - 60)
      })
    end

    read = fn domains ->
      allow!(domains)
      call(:get, "/peer/v1/operator/threads/#{c.work.thread.id}").resp_body
    end

    assert hidden?(read.(["work"]))
    assert read.(["work", "personal"]) =~ "Moved to Quillfeather"
  end

  test "a switch names its login only where the link may hear of it", c do
    logins!()

    for {fields, n} <- [
          {%{profile: "work", model: "opus"}, 0},
          {%{profile: "hobbyhorse", model: "sonnet", effort: :high}, 1}
        ] do
      session!(
        c.work.agent,
        Map.merge(fields, %{
          agent_id: c.work.thread.agent_id,
          thread_id: c.work.thread.id,
          project_id: c.work.project.id,
          status: :ended,
          started_at: DateTime.add(DateTime.utc_now(), n - 60)
        })
      )
    end

    switches = fn domains ->
      allow!(domains)
      answer = call(:get, "/peer/v1/operator/threads/#{c.work.thread.id}")
      assert hidden?(answer.resp_body) == (domains == ["work"])
      for %{"type" => "switch"} = entry <- json_response(answer, 200)["entries"], do: entry
    end

    assert %{"model" => "sonnet", "effort" => "high", "profile" => nil} =
             List.last(switches.(["work"]))

    assert %{"model" => "sonnet", "profile" => "hobbyhorse"} =
             List.last(switches.(["work", "personal"]))

    # So does a pick that waits for the next session.
    c.work.thread
    |> Ecto.Changeset.change(profile: "hobbyhorse", model: "opus")
    |> Repo.update!()

    for {domains, profile} <- [{["work"], nil}, {["work", "personal"], "hobbyhorse"}] do
      allow!(domains)
      answer = call(:get, "/peer/v1/operator/threads/#{c.work.thread.id}")
      assert hidden?(answer.resp_body) == (profile == nil)
      assert %{"thread" => %{"next_switch" => next}} = json_response(answer, 200)
      assert %{"model" => "opus", "profile" => ^profile} = next
    end
  end

  test "an agent there hears no login of the other domain from a worker's status", c do
    key = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    FleetStub.write_key!("annex", key, :agent_work)
    Process.put(:link_key, key)
    on_personal_login!(c.work)
    change!(c.work.worker, harness: :claude, profile: "hobbyhorse", error: "No hobbyhorse here.")

    read = fn domains ->
      allow!(domains)
      call(:get, "/peer/v1/agent/workers/status", %{"limit" => 50}) |> json_response(200)
    end

    assert %{"workers" => [%{"ticket" => "oakfield-7"} = worker]} = read.(["work"])
    assert hidden?(Jason.encode!(worker))
    assert %{"workers" => [%{"profile" => "hobbyhorse"}]} = read.(["work", "personal"])
  end

  test "the last error of a worker on a login of the other domain stays here", c do
    logins!()

    session!(c.work.agent, %{
      kind: :worker,
      ticket_ref: c.work.worker.ticket_ref,
      profile: "hobbyhorse",
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now(),
      stderr_tail: "hobbyhorse is locked"
    })
    |> then(&change!(c.work.worker, session_id: &1.id))

    read = fn domains ->
      allow!(domains)
      %{"workers" => workers} = call(:get, "/peer/v1/snapshot") |> json_response(200)
      Enum.find(workers, &(&1["ref"] == "oakfield-7"))
    end

    assert %{"crashed" => true} = worker = read.(["work"])
    assert hidden?(Jason.encode!(worker))
    assert %{"last_error" => "hobbyhorse is locked"} = read.(["work", "personal"])

    change!(c.work.worker, status: :failed, error: "hobbyhorse is not signed in")
    assert %{"start_error" => "It did not start there."} = worker = read.(["work"])
    assert hidden?(Jason.encode!(worker))
    assert %{"start_error" => "hobbyhorse is not signed in"} = read.(["work", "personal"])
  end

  test "an approval between the two domains stays here", c do
    change!(c.work.hold,
      payload: %{
        "sender_domain" => "work",
        "target_domain" => "personal",
        "target" => "Quillfeather PM"
      }
    )

    read = fn domains ->
      allow!(domains)
      call(:get, "/peer/v1/snapshot").resp_body
    end

    refute read.(["work"]) =~ c.work.hold.ref
    assert read.(["work", "personal"]) =~ c.work.hold.ref

    allow!(["work"])
    {parts, params} = named(:approval, c.work)
    [{verb, path, _plug, _action}] = for {_, _, _, :approve} = route <- routes(), do: route
    assert call(verb, fill(path, parts), params).status == 410
  end

  test "a file of links that cannot be read opens nothing" do
    allow!(["work"])
    assert call(:get, "/peer/v1/snapshot").status == 200

    for broken <- ["[{", ~s({"name":"annex"}), ~s([{"name":"annex","allowed_domains":["all"]}])] do
      File.write!(Ontic.Instances.peers_path(), broken)
      assert call(:get, "/peer/v1/snapshot").status in [401, 503]
    end
  end

  @tag spec: ["ontic.access.req.shared_project", "ontic.access.req.peer_read_api"]
  test "many watches and workers read at once are what each one is by itself", w do
    %{work: work, personal: personal} = w

    {:ok, _opened} =
      Projects.update_autonomy(:owner, personal.project, %{"linked_messages" => true})

    {:ok, alone} = Threads.create_standalone(%{title: "Of no project"})
    chief = Agents.get("chief-of-staff")
    gone = Ecto.UUID.generate()

    woken =
      for world <- [work, personal],
          target <- [
            thread: world.thread.id,
            worker: world.worker.ticket_ref,
            agent: world.agent.id,
            thread: world.helper.id
          ],
          do: target

    # A repository of one domain can wake something of the other.
    for {kind, ref} <-
          woken ++ [thread: alone.id, agent: chief.id, thread: gone, worker: "gone-1"],
        domain <- [:work, :personal] do
      Repo.insert!(%Watch{
        repo_slug: "owner/" <> to_string(domain),
        pr_number: System.unique_integer([:positive]),
        domain: domain,
        target_kind: kind,
        target_ref: ref,
        status: :active,
        wake_on: Watch.default_wake_on(),
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })
    end

    # Of these idle workers the first has a message to answer.
    idle =
      for world <- [work, personal], n <- 1..3 do
        ref = "#{world.project.slug}-idle-#{n}"

        session =
          session!(world.agent, %{
            kind: :worker,
            ticket_ref: ref,
            project_id: world.project.id,
            status: :idle
          })

        insert!(%Worker{
          ticket_ref: ref,
          ticket_id: ref,
          project_id: world.project.id,
          domain: world.project.domain,
          repo: "/tmp/" <> ref,
          queued_at: DateTime.utc_now(),
          status: :started,
          session_id: session.id
        })
      end

    Repo.insert!(%Ontic.Runtime.Inbox.Row{
      session_id: hd(idle).session_id,
      message_id: "m-1",
      text: "One more thing",
      by: :owner
    })

    watches = Ontic.PrWatcher.list()
    each = Map.new(watches, &{&1.id, Scope.watch_domain(&1)})
    assert Scope.watch_domains(watches) == each
    assert each |> Map.values() |> Enum.uniq() |> Enum.sort() == [nil, :personal, :work]

    runs = for worker <- idle, Ontic.Workers.still_working?(worker), do: worker.ticket_ref
    assert runs == [hd(idle).ticket_ref]
    assert Ontic.Workers.still_working(idle) == MapSet.new(runs)

    for {key, one} <- [work: :work, personal: :personal, all: nil] do
      snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, key, true)
      sent = for watch <- snapshot["pr_watches"], do: watch["id"]

      # Over a link for one domain the repository has to be of that domain as well.
      listed =
        for %{id: id, domain: own} <- watches,
            one == nil or (each[id] == one and own == one),
            do: id

      assert Enum.sort(sent) == Enum.sort(listed)
      refs = for worker <- idle, do: worker.ticket_ref

      for %{"ref" => ref, "state" => state} <- snapshot["workers"], ref in refs do
        assert state == if(ref in runs, do: "running", else: "idle")
      end

      # The opened project shows over the link for work alone.
      assert Enum.any?(snapshot["agents"], &(&1["shared"] == true)) == (key == :work)
    end
  end

  @tag spec: "ontic.web.threads.req.linked_watch_form"
  test "Watch PR offers a link with one domain that domain's repositories and targets", c do
    {:ok, _} = Projects.update(:owner, c.work.project, %{repo_key: "northwind/oakfield"})
    # A thread of the work project that goes by the name of the other project's agent.
    change!(c.work.thread, agent_id: c.personal.agent.id, title: nil)

    read = fn domains, params ->
      allow!(domains)
      answer = call(:get, "/peer/v1/operator/pr_watches/form", params)
      %{"repos" => repos, "targets" => targets} = json_response(answer, 200)
      {for(r <- repos, do: r["slug"]), Map.new(targets, &{&1["ref"], &1["name"]}), answer}
    end

    ids = fn world -> [world.agent.id, world.thread.id, world.worker.ticket_ref] end
    {repos, targets, answer} = read.(["work"], %{})
    assert repos == ["northwind/oakfield"]
    for id <- ids.(c.work), do: assert(is_map_key(targets, id))
    assert targets[c.work.thread.id] == "Thread"
    refute String.downcase(answer.resp_body) =~ "quillfeather"

    # A repository of the other domain says no more than none.
    {_repos, _targets, hidden} = read.(["work"], %{"repo" => "owner/quillfeather"})
    assert hidden.resp_body == answer.resp_body

    {repos, targets, _answer} = read.(["work", "personal"], %{})
    assert Enum.sort(repos) == ["northwind/oakfield", "owner/quillfeather"]
    for world <- [c.work, c.personal], id <- ids.(world), do: assert(is_map_key(targets, id))
    assert targets[c.work.thread.id] == "Quillfeather PM"

    # A worker watches its own project's repository alone.
    {_repos, targets, _answer} = read.(["work"], %{"repo" => "northwind/other"})
    refute is_map_key(targets, c.work.worker.ticket_ref)
  end

  @tag spec: "ontic.web.threads.req.linked_header"
  test "a helper's thread names whose it is, and not one that the link may not see", c do
    path = "/peer/v1/operator/threads/#{c.work.helper.id}"
    parent = fn -> json_response(call(:get, path), 200)["thread"]["parent"] end
    allow!(["work"])
    assert parent.() == %{"slug" => "oakfield-pm", "name" => "Oakfield PM"}

    change!(c.work.session, agent_id: c.personal.agent.id)
    assert parent.() == nil
    allow!(["work", "personal"])
    assert %{"name" => "Quillfeather PM"} = parent.()
  end

  @tag spec: "ontic.workers.linked_card"
  test "the card of a worker tells a link with one domain nothing of the other", c do
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    ref = c.work.worker.ticket_ref

    session =
      session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: ref,
        domain: :work,
        status: :ended,
        end_reason: :quota,
        ended_at: DateTime.utc_now()
      })

    change!(c.work.worker, %{
      session_id: session.id,
      worktree: "/srv/trees/" <> ref,
      started_by_agent_id: c.personal.agent.id,
      started_at: DateTime.utc_now(),
      error: "The personal login is out.",
      setup_log: "no lock in:/srv/trees/oak/app, see https://example.com/a/b and ~/notes/lock.md"
    })

    peek = fn -> json_response(call(:get, "/peer/v1/operator/workers/#{ref}/peek"), 200) end

    read = fn ->
      card = call(:get, "/peer/v1/operator/workers/" <> ref)
      assert card.status == 200
      card = Jason.decode!(card.resp_body)
      rows = json_response(call(:get, "/peer/v1/snapshot"), 200)["workers"]
      offered = card["retry"]["allowed"] ++ card["retry"]["refused"]

      {card, Enum.find(rows, &(&1["ref"] == ref)),
       offered |> Enum.map(& &1["domain"]) |> Enum.uniq()}
    end

    allow!(["work", "personal"])
    {card, row, domains} = read.()
    assert card["facts"]["worktree"] == "/srv/trees/" <> ref
    assert card["facts"]["ended"]
    assert row["started"]["by"] == "Quillfeather PM"
    assert %{"profile" => "personal", "domain" => "personal"} = row["runs_on"]
    assert "personal" in domains
    assert peek.()["error"] == "The personal login is out."
    assert peek.()["setup_problem"] =~ "in:/srv/trees/oak/app, see"
    assert card["setup_problem"] == peek.()["setup_problem"]

    allow!(["work"])
    {card, row, domains} = read.()
    assert card["facts"]["worktree"] == ref
    assert row["started"]["at"]
    refute row["started"]["by"]
    assert row["runs_on"]["harness"] == "claude"
    for said <- ~w(profile account domain), do: refute(row["runs_on"][said])
    assert domains == ["work"]
    refute is_map_key(peek.(), "error")
    # A path keeps its last folder, and a web address stays.
    assert peek.()["setup_problem"] =~ "in:app, see https://example.com/a/b and lock.md"
    assert card["setup_problem"] == peek.()["setup_problem"]

    # It cannot name a login that it does not read.
    login = %{"harness" => "claude", "profile" => "personal"}

    for named <- [login, Map.delete(login, "harness"), Map.delete(login, "profile")] do
      body = Map.put(named, "ticket_ref", ref)
      refused = call(:post, "/peer/v1/operator/workers/retry", body)
      assert json_response(refused, 422)["error"] == "This link has no such login here."
    end
  end

  test "a worker's row says it has a Diff to a link that may read its folder", c do
    root = Ontic.TestTmp.dir!("trees")
    File.mkdir!(Path.join(root, ".git"))
    ref = c.work.worker.ticket_ref
    session = session!(Agents.get("worker"), %{kind: :worker, ticket_ref: ref, domain: :work})
    change!(c.work.worker, session_id: session.id, worktree: root)

    diff = fn domains ->
      allow!(domains)
      %{"workers" => rows} = json_response(call(:get, "/peer/v1/snapshot"), 200)
      row = Enum.find(rows, &(&1["ref"] == ref))
      refute Jason.encode!(row) =~ root
      row["diff"]
    end

    assert diff.(["work"])
    {:ok, _} = Projects.update(:owner, c.personal.project, %{workdir: root, repo_key: nil})
    assert diff.(["work"]) == nil
    assert diff.(["work", "personal"])

    change!(Repo.reload!(c.work.worker), worktree_removed_at: DateTime.utc_now())
    assert diff.(["work", "personal"]) == nil
  end

  @tag spec: "ontic.attention.command_rows"
  test "a command's message that reached nobody names whom only to a link that may know", c do
    alias Ontic.CommandRoutines.{Routine, Run}
    now = DateTime.utc_now()

    # An agent of the other project asked for the second run.
    said! = fn asked_by ->
      routine =
        Repo.insert!(%Routine{
          name: "Nightly copy",
          script: "make copy",
          domain: :work,
          cron: "47 4 * * *",
          project_id: c.work.project.id,
          agent_id: c.work.agent.id
        })

      Repo.insert!(%Run{
        routine_id: routine.id,
        trigger: "scheduled",
        name: routine.name,
        script: routine.script,
        folder: "~",
        time_limit_minutes: 240,
        started_at: now,
        finished_at: now,
        outcome: "ok",
        tell: "failed",
        tell_kind: "asked",
        asked_by_agent_id: asked_by.id,
        result: "Copied"
      })
    end

    own = said!.(c.work.agent)
    other = said!.(c.personal.agent)

    readers = fn domains ->
      allow!(domains)
      waiting = json_response(call(:get, "/peer/v1/snapshot"), 200)["waiting"]
      by = Map.new(waiting, &{&1["id"], &1["reader"]})
      assert is_map_key(by, "command-result-" <> other.id)
      for run <- [own, other], do: by["command-result-" <> run.id]
    end

    assert readers.(["work", "personal"]) == ["Oakfield PM", "Quillfeather PM"]
    assert readers.(["work"]) == ["Oakfield PM", nil]
  end

  # What Ontic's own agents ask outside any project: a machine that serves one domain alone shows it
  # over a link for that domain, and the owner answers it there. Nothing else of theirs goes out.
  @own_work %{project_id: nil, harness: :claude, profile: "work", domain: :work}
  @own_home %{@own_work | profile: "home", domain: :personal}

  defp serves!(domains), do: put_env(Ontic.Instances.Config, domains: domains)

  defp ask(method, path, params \\ %{}), do: call(method, "/peer/v1" <> path, params)

  defp decision!(session) do
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1}
    options = [%{"label" => "Yes"}, %{"label" => "No"}]
    asked = %{topic: "The disk", question: "Clear the cache?", options: options}
    {:ok, hold} = Holds.open_decision_ask(row, asked)
    hold
  end

  defp tool!(session, attrs \\ []) do
    n = System.unique_integer([:positive]) + 800_000

    insert!(
      struct!(
        %Hold{
          n: n,
          ref: Hold.ref(n),
          kind: :tool,
          tool: "Bash",
          target: "rm -rf cache",
          payload: %{"command" => "rm -rf cache"},
          status: :pending,
          agent_id: session.agent_id,
          session_id: session.id
        },
        attrs
      )
    )
  end

  defp on_home(hold) do
    answer = ask(:get, "/snapshot") |> json_response(200)
    Enum.find(answer["waiting"], &(&1["detail"]["hold"]["ref"] == hold.ref))
  end

  # As an agent of the other machine reads it with `status.waiting`.
  defp in_status?(hold, link) do
    opts = [link: link, work_only: link == :work]
    {:ok, answer} = Status.for_link(:waiting, %{}, DateTime.utc_now(), opts)
    backing = for i <- Repo.all(Pending.Item), i.refs["hold_id"] == hold.id, do: i.id
    ids = Enum.map(answer.items, & &1.id) ++ Enum.map(answer.holds, & &1.ref)
    Enum.any?([hold.ref | backing], &(&1 in ids))
  end

  defp deny(hold),
    do: ask(:post, "/operator/approvals/tool_hold/hold-#{hold.ref}", %{"decision" => "deny"})

  defp status(hold), do: Holds.get(hold.ref).status

  describe "a card of Ontic's own agents" do
    setup do
      {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
      {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
      :ok
    end

    for slug <- ["operator", "chief-of-staff"] do
      test "a machine for work alone shows a work link what #{slug} asks, and takes the answer" do
        serves!([:work])
        allow!(["work"])
        session = session!(Agents.get(unquote(slug)), @own_work)
        [asked, held] = [decision!(session), tool!(session)]

        for hold <- [asked, held] do
          assert %{"domain" => "work", "who" => who} = on_home(hold)
          assert who == Agents.get(unquote(slug)).name
          assert in_status?(hold, :work)
        end

        assert deny(held).status == 200
        assert status(held) == :denied

        body = %{"decision" => "decide", "choice" => "Yes", "digest" => on_home(asked)["digest"]}
        answer = ask(:post, "/operator/approvals/decision_ask/decision-#{asked.ref}", body)
        assert %{"outcome" => "kept"} = json_response(answer, 200)
        assert %{"choice" => "Yes"} = Holds.get(asked.ref).answer
        refute on_home(asked)
      end

      test "what #{slug} asks stays on a machine with both domains, and off a link for the other" do
        session = session!(Agents.get(unquote(slug)), @own_work)
        [asked, held] = [decision!(session), tool!(session)]

        for {here, link} <-
              [{[:work, :personal], :work}, {[:work, :personal], :personal}] ++
                [{[:work], :personal}] do
          serves!(here)
          allow!([to_string(link)])

          for hold <- [asked, held] do
            refute on_home(hold)
            refute in_status?(hold, link)
          end

          assert deny(held).status == 410
          body = %{"decision" => "decide", "choice" => "Yes"}
          path = "/operator/approvals/decision_ask/decision-#{asked.ref}"
          assert ask(:post, path, body).status == 410
          assert {status(asked), status(held)} == {:pending, :pending}
        end
      end
    end

    test "a machine for personal alone does the same over a link for personal" do
      serves!([:personal])
      allow!(["personal"])
      held = tool!(session!(Agents.get("operator"), @own_home))
      assert %{"domain" => "personal"} = on_home(held)
      assert in_status?(held, :personal)
      assert deny(held).status == 200
    end

    test "a card that names anything of the other domain stays here", c do
      garden = c.personal.project
      serves!([:work])
      allow!(["work"])
      operator = Agents.get("operator")
      work = session!(operator, @own_work)

      {:ok, %{fact: fact}} =
        Ontology.assert(:owner, %{
          subject_id: garden.node_id,
          predicate: "note",
          value: "water the beans",
          project_id: garden.id
        })

      {:ok, thread} =
        Threads.create_standalone(%{title: "Beans", harness: :claude, profile: "home"},
          by: :owner
        )

      helper = %{kind: :helper, parent_session_id: session!(operator, @own_home).id}
      side = %{"sender_domain" => "work", "target_domain" => "personal"}
      far = session!(c.personal.agent, @own_work)

      hidden = [
        project: tool!(work, project_id: garden.id),
        session: tool!(session!(operator, @own_home)),
        "the session's own domain": tool!(session!(operator, %{@own_work | domain: :personal})),
        login: tool!(session!(operator, %{@own_work | profile: "home"})),
        "the session's project": tool!(session!(operator, %{@own_work | project_id: garden.id})),
        "the session's thread":
          tool!(session!(operator, Map.put(@own_work, :thread_id, thread.id))),
        "the session's parent": tool!(session!(operator, Map.merge(@own_work, helper))),
        side: tool!(work, payload: side),
        message: tool!(work, kind: :cross_domain),
        fact: tool!(work, cites: [fact.id]),
        "named project": tool!(work, payload: %{"project_id" => garden.id}),
        "named node": tool!(work, payload: %{"about" => [%{"node_id" => garden.node_id}]}),
        "named agent": tool!(work, payload: %{"agent_id" => c.personal.agent.id}),
        "named session": tool!(work, payload: %{"target_session_id" => far.id}),
        "named thread": tool!(work, payload: %{"thread_id" => thread.id})
      ]

      for {name, hold} <- hidden do
        refute on_home(hold), "#{name} shows on Home"
        refute in_status?(hold, :work), "#{name} shows in status.waiting"
        assert deny(hold).status == 410, "#{name} can be answered"
        assert status(hold) == :pending
      end

      # Its item is no way around the hold, nor is one whose session is gone, and one with nothing
      # of the other domain is open.
      [closed, gone, open] =
        for {hold, session} <- [
              {hidden[:fact], work.id},
              {tool!(work), Ecto.UUID.generate()},
              {tool!(work), work.id}
            ] do
          refs = %{"hold_id" => hold.id, "session_id" => session}

          row = %{
            agent_id: operator.id,
            project_id: nil,
            kind: :hold,
            summary: "Held",
            refs: refs
          }

          {:ok, {_change, item}} =
            Ledger.transact({:system, :test}, "Its item", &{:ok, Pending.open!(&1, row)})

          ask(:get, "/operator/approvals/hold/item-#{item.id}/asks").status
        end

      assert {closed, gone} == {410, 410}
      # A card that the link sees, whose questions stay here.
      assert open == 403
    end

    test "a card without a session goes by the login that its agent has today" do
      serves!([:work])
      allow!(["work"])
      operator = Agents.get("operator")
      version = Agents.current_version(operator)
      held = tool!(%{id: nil, agent_id: operator.id})

      for {domain, status} <- [personal: 410, work: 200] do
        {:ok, _} = Domains.set_profile_domain(:owner, {version.harness, version.profile}, domain)
        assert on_home(held) != nil == (domain == :work)
        assert deny(held).status == status
      end
    end

    test "the chat behind such a card, and questions about it, stay here" do
      serves!([:work])
      allow!(["work"])
      hold = decision!(session!(Agents.get("operator"), @own_work))

      assert %{"asks_off" => "This machine answers" <> _} = row = on_home(hold)
      refute is_map_key(row, "asks_domain")
      asks = "/operator/approvals/decision_ask/decision-#{hold.ref}/asks"
      assert ask(:get, asks).status == 403
      assert ask(:post, asks, %{"question" => "Why?", "digest" => row["digest"]}).status == 403
      assert ask(:get, "/operator/threads/operator").status == 403
    end

    @tag spec: "ontic.attention.remote_approvals"
    test "Home on the other machine draws the card and sends the answer" do
      serves!([:work])
      allow!(["work"])
      FleetStub.loop!("annex")
      Process.put(:link_key, "key-for-annex")
      hold = decision!(session!(Agents.get("operator"), @own_work))
      snapshot = ask(:get, "/snapshot") |> json_response(200)
      peer = Map.merge(Ontic.Fleet.Store.get("annex"), %{snapshot: snapshot, status: :online})

      assert [row] = for(%{kind: :decision_ask} = row <- Ontic.Fleet.Remote.rows([peer]), do: row)
      assert %{data: %{domain: :work, hold: %{ref: ref}}} = row
      assert ref == hold.ref

      assert {:ok, "kept"} =
               Ontic.Fleet.Remote.decide_approval("annex", {row.kind, row.data.remote_id},
                 decision: "decide",
                 choice: "Yes",
                 digest: row.data.digest
               )

      assert %{"choice" => "Yes"} = Holds.get(hold.ref).answer
    end
  end
end
