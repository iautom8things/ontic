defmodule Ontic.Threads.OwnDomainTest do
  # A chat with no project that was personal stays personal when its login turns to work, for each
  # read that names threads, a link for work included.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :domains
  @moduletag spec: "ontic.domains.req.thread_domain_now"

  import Ontic.ToolsHelpers, only: [ctx: 1, session!: 2]

  alias Ontic.{Agents, Domains, FleetStub, Projects, Repo, Threads}
  alias OnticWeb.DomainFocus

  @login {:claude, "personal"}

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.link!("annex", [:work])
    FleetStub.write_key!("annex", "operator-key")
    {:ok, seeded: seeded, plain: Agents.get("plain")}
  end

  defp thread!(plain, title, picks \\ %{}) do
    {harness, profile} = @login
    attrs = Map.merge(%{agent: plain, title: title, harness: harness, profile: profile}, picks)
    {:ok, thread} = Threads.create_standalone(attrs, by: :owner)
    thread
  end

  # A session on a login marked work reads work.
  defp said!(plain, thread) do
    ended = %{status: :ended, end_reason: :finished, ended_at: DateTime.utc_now()}
    ran = %{thread_id: thread.id, profile: thread.profile, domain: :work}
    session!(plain, Map.merge(ran, ended))
  end

  defp mark!(domain), do: {:ok, _} = Domains.set_profile_domain(:owner, @login, domain)

  # What annex reads at `path`, over the request that this machine would send.
  defp annex(path) do
    Req.Test.stub(Ontic.Req, fn conn ->
      conn
      |> put_req_header("x-ontic-peer", "annex")
      |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
    end)

    {:ok, key} = File.read(Ontic.Fleet.Peer.key_path("annex", :operator))
    options = [plug: {Req.Test, Ontic.Req}, retry: false, decode_body: false]
    Req.get!([url: "http://127.0.0.1" <> path, auth: {:bearer, key}] ++ options)
  end

  test "a personal chat stays out of every read for work after its login is marked work", c do
    mark!(:personal)
    old = thread!(c.plain, "Quillfeather notes")
    said!(c.plain, old)
    assert old.domain == :personal

    mark!(:work)
    new = thread!(c.plain, "Larkspur notes")
    said!(c.plain, new)
    assert new.domain == :work

    assert Threads.domain(Repo.reload!(old)) == :personal
    assert Threads.domain(Repo.reload!(new)) == :work

    # The lists of a page under a focus.
    lookup = DomainFocus.lookup()
    row = %{thread: Repo.reload!(old), project: nil}
    assert DomainFocus.domain_of(row, lookup) == :personal

    rows =
      for row <- Agents.Presence.threads(Agents.list()),
          row[:thread_id] in [old.id, new.id],
          do: row

    domains = Map.new(rows, &{&1.thread_id, DomainFocus.domain_of(&1, lookup)})
    assert domains == %{old.id => :personal, new.id => :work}

    # An agent on a work login.
    work = ctx(session!(c.plain, %{profile: "work", domain: :work}))
    {:ok, %{threads: threads}} = Ontic.Tools.call(work, "status.threads", %{"status" => "all"})
    listed = Enum.map(threads, & &1.to)
    assert new.id in listed
    refute old.id in listed
    {:ok, sessions} = Ontic.Tools.call(work, "status.sessions", %{"q" => ""})
    refute inspect(sessions) =~ "Quillfeather"
    assert inspect(sessions) =~ "Larkspur"

    # A machine linked for work alone.
    assert annex("/peer/v1/operator/threads/#{new.id}").status == 200
    refused = annex("/peer/v1/operator/threads/#{old.id}")
    assert refused.status in [403, 404]
    refute refused.body =~ "Quillfeather"
    snapshot = annex("/peer/v1/snapshot").body
    assert snapshot =~ "Larkspur notes"
    refute snapshot =~ "Quillfeather"
  end

  test "a switch of the login makes a chat personal for good, and one before the first message does not",
       c do
    mark!(:personal)
    work = %{profile: "work"}
    fresh = thread!(c.plain, "Not begun")
    begun = fresh
    assert {:ok, %{domain: :work} = fresh} = Threads.update(fresh, work, by: :owner)
    assert Threads.stays_personal(begun) == nil
    said!(c.plain, fresh)

    assert {:ok, %{domain: :personal} = turned} =
             Threads.update(fresh, %{profile: "personal"}, by: :owner)

    assert {:ok, %{domain: :personal} = back} = Threads.update(turned, work, by: :owner)
    assert Threads.domain(back) == :personal
    assert Threads.stays_personal(turned) =~ "This chat stays personal."
    assert Threads.stays_personal(back) == nil
  end

  test "a project decides, and a chat taken out of one keeps that domain", c do
    {:ok, home} = Projects.create(:owner, %{name: "Beds", slug: "beds", domain: :personal})
    thread = thread!(c.plain, "Plan", %{profile: "work"})
    said!(c.plain, thread)
    assert Threads.domain(thread) == :work

    {:ok, thread} = Threads.attach_project(thread, home)
    {:ok, thread} = Threads.attach_project(thread, nil)
    assert Threads.domain(thread) == :personal

    {:ok, thread} = Threads.attach_project(thread, c.seeded.triage)
    {:ok, thread} = Threads.attach_project(thread, nil)
    assert Threads.domain(thread) == :work
  end
end
