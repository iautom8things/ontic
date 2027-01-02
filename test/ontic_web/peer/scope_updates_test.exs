defmodule OnticWeb.Peer.ScopeUpdatesTest do
  # Which threads and sessions keep a link for one domain from updating this machine.
  # async: false -- it clears the committed seeds, whose work project no personal machine holds.
  use Ontic.DataCase, async: false

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.one_domain_link"

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Agents, Domains, Ledger, Projects, Repo}
  alias Ontic.Projects.{Project, Setup}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias OnticWeb.{LinkedAutonomy, LinkedFolders, LinkedProjectEdit}
  alias OnticWeb.Peer.Scope

  setup do
    Ontic.DataCase.truncate_seeds!()
    put_env(Ontic.Bw, Keyword.put(Ontic.Env.get(Ontic.Bw, []), :boards, []))
    put_env(Ontic.Runtime.Profiles, root: Ontic.TestTmp.dir!("profiles"), check_installed: true)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    :ok
  end

  defp serves!(domain),
    do: put_env(Ontic.Instances.Config, domains: [domain], enabled_harnesses: [:claude])

  defp agent!(slug) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: slug,
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "home",
        permission: :ask
      })

    agent
  end

  defp insert!(row) do
    {:ok, {_change, row}} =
      Ledger.transact({:system, :test}, "A fixture", fn _change -> {:ok, Repo.insert!(row)} end)

    row
  end

  defp thread!(agent, profile),
    do: insert!(%Thread{agent_id: agent.id, harness: :claude, profile: profile, permission: :ask})

  defp session!(agent, domain, fields \\ %{}) do
    version = Agents.current_version(agent)

    insert!(
      struct!(
        %Session{
          agent_id: agent.id,
          agent_version_id: version.id,
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "home",
          domain: domain,
          status: :ended,
          started_at: DateTime.utc_now()
        },
        fields
      )
    )
  end

  @tag spec: "ontic.web.project.req.linked_autonomy"
  test "a link that sees the whole machine changes a project's autonomy, but nothing of the other domain" do
    serves!(:personal)
    # The kinds went with the seeds, so the project goes in without its node.
    project =
      insert!(%Project{
        slug: "garden",
        name: "Garden",
        domain: :personal,
        home_instance_id: Ontic.Instances.reconcile!().id
      })

    {:ok, project} = Projects.update_autonomy(:owner, project, %{"cross_domain" => true})
    change = %{"was" => false, "now" => true}
    run = &LinkedAutonomy.run(project.slug, %{"changes" => &1}, [:personal], true)

    assert {:ok, %{"writes" => true, "settings" => settings}} = run.(%{"jira_edit" => change})
    assert settings["jira_edit"]
    refute is_map_key(settings, "cross_domain") or is_map_key(settings, "linked_messages")
    assert {:error, _why} = run.(%{"linked_messages" => change})
    # What the link does not hear of stays as it was.
    assert %{"cross_domain" => true, "jira_edit" => true} = kept = Repo.reload!(project).autonomy
    refute kept["linked_messages"]
  end

  @tag spec: "ontic.web.project.req.linked_edit"
  test "a link that sees the whole machine takes every folder that its picker shows" do
    root = Path.join(File.cwd!(), ".whole-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    loose = Path.join(root, "loose")
    File.mkdir_p!(loose)
    put_env(Ontic.Repos, roots: [root], domain_rules: [], work_owners: [])

    project =
      insert!(%Project{
        slug: "garden",
        name: "Garden",
        domain: :personal,
        home_instance_id: Ontic.Instances.reconcile!().id
      })

    changes = %{"workdir" => %{"was" => "", "now" => loose}}
    save = fn -> LinkedProjectEdit.run(project.slug, %{"changes" => changes}, [:personal]) end
    new = %{"slug" => "plum", "name" => "Plum", "domain" => "personal", "folder" => loose}
    offer = fn -> Setup.offer(new, [:personal]) end
    shown = fn -> LinkedFolders.answer(%{"path" => loose}, [:personal]) end

    # It serves work too, so the link gets what is known to be personal alone.
    put_env(Ontic.Instances.Config, domains: [:work, :personal], enabled_harnesses: [:claude])
    assert %{"refused" => _} = shown.()
    assert {:error, _why} = save.()
    assert {:cannot, _why} = offer.()

    serves!(:personal)
    assert %{"folder" => %{"path" => ^loose, "way_only" => false}} = shown.()
    assert :can = offer.()
    assert {:ok, %{"project" => %{"workdir" => ^loose}}} = save.()
  end

  test "a thread on an unmarked login is work" do
    serves!(:personal)
    agent = agent!("gardener")
    assert Scope.sees_all?([:personal])
    # Its session was stored under the login it had, and the thread decides.
    session!(agent, :work, %{thread_id: thread!(agent, "home").id})
    assert Scope.sees_all?([:personal])
    thread!(agent, "unmarked")
    refute Scope.sees_all?([:personal])
  end

  test "a thread on a personal login is personal" do
    serves!(:work)
    agent = agent!("gardener")
    thread!(agent, "unmarked")
    assert Scope.sees_all?([:work])
    thread!(agent, "home")
    refute Scope.sees_all?([:work])
  end

  for {only, other} <- [personal: :work, work: :personal] do
    test "a #{other} session without a thread refuses a link for #{only}, but not Ontic's own" do
      serves!(unquote(only))
      own = agent!("operator")
      chat = session!(own, unquote(other))
      session!(own, unquote(other), %{kind: :helper, parent_session_id: chat.id})
      agent = agent!("gardener")
      session!(agent, unquote(only))
      assert Scope.sees_all?([unquote(only)])
      session!(agent, unquote(other))
      refute Scope.sees_all?([unquote(only)])
    end
  end
end
