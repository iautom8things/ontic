Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.OneDomainAgentsTest do
  # What agents on a linked machine read here with their key, over a link for work alone, for
  # personal alone and for both.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.one_domain_link"

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FleetStub, Instances, Projects, Repo, Threads, WorkersHelpers}
  alias Ontic.Fleet.Line
  alias Ontic.Holds.Hold

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()

    for domain <- [:work, :personal],
        do: FleetStub.write_key!("annex", key(domain), scope(domain))

    {:ok, work: world!("Oakfield", :work), personal: world!("Quillfeather", :personal)}
  end

  defp key(domain), do: "made-up-#{domain}"
  defp scope(:work), do: :agent_work
  defp scope(:personal), do: :agent_personal

  defp link!(domains) do
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(Instances.peers_path(), Jason.encode!([entry]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  # A project with an agent, a thread, its session and a worker, on the work login.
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
        profile: "work",
        permission: :ask
      })

    {:ok, thread} = Threads.create(project, %{title: name <> " plan"}, by: :owner)
    thread = thread |> Ecto.Changeset.change(agent_id: agent.id) |> Repo.update!()
    session = session!(agent, %{thread_id: thread.id, project_id: project.id, domain: :work})
    ref = "adhoc-#{slug}-1"

    WorkersHelpers.insert_worker!(%{
      ticket_ref: ref,
      title: name <> " import",
      project_id: project.id,
      status: :failed,
      mode: :prompt,
      repo: "home/" <> slug,
      start_ids: [Ecto.UUID.generate()]
    })

    %{name: name, slug: slug, agent: agent, thread: thread, session: session, worker: ref}
  end

  defp call(domain, method, path, params \\ %{}) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer " <> key(domain))
    |> put_req_header("x-ontic-agent", "bridge-pm")
    |> put_req_header("x-ontic-session", "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11")
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/agent" <> path, params)
  end

  defp listed(domain, params \\ %{}) do
    answer = call(domain, :get, "/threads", params)
    {for(row <- json_response(answer, 200)["threads"], do: row["to"]), answer.resp_body}
  end

  defp workers(domain, params \\ %{"limit" => 50}) do
    answer = call(domain, :get, "/workers/status", params) |> json_response(200)
    for worker <- answer["workers"], do: worker["ticket"]
  end

  # The words for a thing of the other domain are those for none.
  defp same_as_none!(domain, method, path, param, known) do
    [said, none] =
      for value <- [known, "no-such"] do
        call(domain, method, path, %{param => value, "text" => "Hi."})
        |> json_response(422)
        |> Map.fetch!("error")
        |> String.replace(value, "it")
      end

    assert said == none
  end

  for {only, other} <- [work: :personal, personal: :work] do
    test "over a link for #{only} alone agents read and reach nothing #{other}", c do
      {only, seen, closed} = {unquote(only), c[unquote(only)], c[unquote(other)]}
      link!([only])

      {rows, body} = listed(only)
      assert seen.thread.id in rows and seen.agent.slug in rows
      refute body =~ ~r/#{closed.name}/i
      assert {[], _} = listed(only, %{"q" => closed.slug})
      assert {[_ | _], _} = listed(only, %{"project" => seen.slug, "agent" => seen.agent.slug})
      same_as_none!(only, :get, "/threads", "project", closed.slug)
      same_as_none!(only, :get, "/threads", "agent", closed.agent.slug)

      assert workers(only) == [seen.worker]
      assert workers(only, %{"ticket_ref" => closed.worker}) == []
      read = call(only, :get, "/workers/read", %{"ticket_ref" => seen.worker})
      assert json_response(read, 200)["ticket"] == seen.worker

      for {method, path} <- [
            get: "/workers/read",
            post: "/workers/stop",
            post: "/workers/message"
          ],
          do: same_as_none!(only, method, path, "ticket_ref", closed.worker)

      # The same over the stream that the other machine holds open.
      ask = &Line.answer("annex", %{"kind" => &1, "domain" => to_string(only), "params" => &2})

      for params <- [
            %{},
            %{"limit" => 50},
            %{"ticket_ref" => seen.worker},
            %{"ticket_ref" => closed.worker}
          ] do
        assert {200, line} = ask.("worker-status", params)
        route = call(only, :get, "/workers/status", params) |> json_response(200)
        assert Jason.decode!(line) == route
        refute line =~ ~r/#{closed.name}/i
      end

      for ref <- [seen.worker, closed.worker, "no-such"] do
        params = %{"ticket_ref" => ref}
        route = call(only, :get, "/workers/read", params)
        assert {status, line} = ask.("worker-read", params)
        assert {status, Jason.decode!(line)} == {route.status, Jason.decode!(route.resp_body)}
      end

      assert {200, body} = ask.("threads", %{})
      assert body =~ seen.thread.id
      refute body =~ ~r/#{closed.name}/i
      assert {422, body} = ask.("session", %{"id" => closed.session.id})
      assert body =~ "No session has the id"

      assert %{"error" => _} =
               call(only, :get, "/sessions/" <> closed.session.id) |> json_response(422)
    end
  end

  defp hold!(session, project_id) do
    n = System.unique_integer([:positive]) + 800_000
    agent = Agents.get(session.agent_id)

    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "An ask", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :ask,
           target: "Which way, #{agent.name}?",
           status: :pending,
           agent_id: agent.id,
           session_id: session.id,
           project_id: project_id
         })}
      end)

    hold
  end

  defp logins!(profiles) do
    rows =
      for profile <- profiles,
          do: %{
            "tool" => "claude",
            "profile" => profile,
            "window" => "7d",
            "state" => "ok",
            "used_percent" => 40,
            "cache_fetched_at" => "2026-12-29T10:00:00Z"
          }

    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")
    File.write!(file, Jason.encode!(rows))
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)
    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])
  end

  @tag spec: ["ontic.tools.status_elsewhere", "ontic.tools.status_usage"]
  test "what waits, runs and ended there and its logins go out for the link's domain alone", c do
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    logins!(["work", "home", "unmarked"])

    for %{agent: agent, session: session, worker: ref} <- [c.work, c.personal] do
      hold!(session, agent.project_id)

      ended = %{status: :ended, end_reason: :quota, ended_at: DateTime.utc_now()}
      session!(agent, Map.put(ended, :project_id, agent.project_id))

      session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: ref,
        project_id: agent.project_id,
        harness: :claude,
        profile: "work",
        domain: :work
      })
    end

    # A message between the two domains names an agent of each.
    Ontic.ToolsHelpers.held_message!(c.work.session, c.personal.slug, "Hi.",
      target: c.personal.session,
      name: c.personal.agent.name
    )

    read = fn domain ->
      Map.new(~w(waiting worker-sessions sessions usage), fn kind ->
        answer = call(domain, :get, "/" <> kind)
        body = json_response(answer, 200)
        ask = %{"kind" => kind, "domain" => to_string(domain), "params" => %{}}
        # The same over the stream that the other machine holds open.
        assert {200, line} = Line.answer("annex", ask)
        assert line |> Jason.decode!() |> Map.keys() == Map.keys(body)
        {kind, {body, answer.resp_body <> line}}
      end)
    end

    for {only, seen, closed, login} <- [
          {:work, c.work, c.personal, "work"},
          {:personal, c.personal, c.work, "home"}
        ] do
      link!([only])
      said = read.(only)
      for {_kind, {_body, text}} <- said, do: refute(text =~ ~r/#{closed.name}/i)

      {waiting, _} = said["waiting"]
      assert [%{"target" => "Which way, " <> _}] = waiting["holds"]
      {workers, _} = said["worker-sessions"]
      assert [%{"ticket" => ref} = worker] = workers["workers"]
      assert ref == seen.worker
      # The personal project's worker runs on the work login, which stays unnamed.
      assert worker["profile"] == if(only == :work, do: "work")
      {sessions, _} = said["sessions"]
      assert [%{"end_reason" => "quota", "can_go_on" => "no"}] = sessions["ended"]
      {usage, text} = said["usage"]
      assert [%{"login" => ^login, "windows" => [%{"used_percent" => _}]}] = usage["logins"]
      assert usage["only_marked"] == to_string(only)
      for other <- ["home", "unmarked", "work"] -- [login], do: refute(text =~ ~s("#{other}"))
    end

    link!([:work, :personal])
    said = read.(:personal)
    assert {%{"logins" => [_, _, _]}, _} = said["usage"]
    assert {%{"ended" => [_, _]}, _} = said["sessions"]
    assert {%{"workers" => [_, _]}, _} = said["worker-sessions"]
    # A work key over the same link still hears of no login that is not known to be of work.
    assert {%{"logins" => [%{"login" => "work"}]}, _} = read.(:work)["usage"]
  end

  for {only, other} <- [work: :personal, personal: :work] do
    @tag spec: "ontic.access.req.peer_bearer"
    test "over a link for #{only} alone the #{other} key opens no route", c do
      {only, other} = {unquote(only), unquote(other)}
      link!([only])
      slug = c[other].slug

      message = %{
        "message_id" => "msg-" <> Ecto.UUID.generate(),
        "to" => slug <> "-pm",
        "text" => "Hi.",
        "via" => "messages.send",
        "sender_session_id" => Ecto.UUID.generate(),
        "sender_name" => "bridge-pm"
      }

      for {method, path, params} <- [
            {:get, "/threads", %{}},
            {:get, "/workers/status", %{"limit" => 50}},
            {:post, "/workers/stop", %{"ticket_ref" => c[other].worker}},
            {:post, "/workers/start", %{"prompt" => "Do it.", "project" => slug}},
            {:post, "/threads", %{"title" => "Plan", "brief" => "Do it.", "project" => slug}},
            {:post, "/messages/deliver", message}
          ] do
        assert %{"error" => why} = call(other, method, path, params) |> json_response(422)
        assert why =~ "does not let annex see anything #{other}."
      end
    end
  end

  @tag spec: "ontic.access.req.peer_bearer"
  test "the agent keys of a machine that is not listed open no route" do
    File.write!(Instances.peers_path(), "[]")
    File.chmod!(Instances.peers_path(), 0o600)

    for key <- [:work, :personal] do
      assert %{"error" => "wrong peer key"} =
               key |> call(:get, "/threads", %{}) |> json_response(401)
    end
  end

  test "over a link for both a personal key reads both", c do
    link!([:work, :personal])
    {rows, _} = listed(:personal)
    assert c.work.thread.id in rows and c.personal.thread.id in rows
    assert Enum.sort(workers(:personal)) == Enum.sort([c.work.worker, c.personal.worker])
  end
end
