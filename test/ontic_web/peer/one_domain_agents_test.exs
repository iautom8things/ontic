Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.OneDomainAgentsTest do
  # What agents on a linked machine read here with their key, over a link for work alone, for
  # personal alone and for both.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.one_domain_link"

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FleetStub, Instances, Projects, Repo, Threads, WorkersHelpers}
  alias Ontic.Fleet.Line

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
      assert {200, body} = ask.("threads", %{})
      assert body =~ seen.thread.id
      refute body =~ ~r/#{closed.name}/i
      assert {422, body} = ask.("session", %{"id" => closed.session.id})
      assert body =~ "No session has the id"

      assert %{"error" => _} =
               call(only, :get, "/sessions/" <> closed.session.id) |> json_response(422)
    end
  end

  test "over a link for personal alone the work key reads nothing", c do
    link!([:personal])
    assert {[], _} = listed(:work)
    assert workers(:work) == []
    same_as_none!(:work, :post, "/workers/stop", "ticket_ref", c.work.worker)
  end

  test "over a link for both a personal key reads both", c do
    link!([:work, :personal])
    {rows, _} = listed(:personal)
    assert c.work.thread.id in rows and c.personal.thread.id in rows
    assert Enum.sort(workers(:personal)) == Enum.sort([c.work.worker, c.personal.worker])
  end
end
