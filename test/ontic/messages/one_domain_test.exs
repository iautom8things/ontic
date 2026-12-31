Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Messages.OneDomainTest do
  # What agents write over a link that serves one domain. This machine is "homebox", the
  # other "annex", which answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.domains.req.one_domain_messages"

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, FleetStub, Instances, Messages, Projects, Repo, ToolsHelpers}
  alias Ontic.Fleet.Outbox
  alias Ontic.Runtime.Inbox
  alias Ontic.Tools.Context
  alias Ontic.Tools.Workers, as: WorkerTools

  @switch "Share with work-only machines"

  setup do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    link!(["work"])
    env_pm!()
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp open!(project) do
    {:ok, project} = Projects.update_autonomy(:owner, project, %{"linked_messages" => true})
    project
  end

  defp caller(agent, attrs \\ %{}),
    do: agent |> ToolsHelpers.session!(attrs) |> Context.for_session()

  defp write(caller, to \\ "annex/triage-pm"),
    do: Messages.send(caller, to, "Is it ready?", "messages.send")

  defp outbox(caller),
    do: Repo.all(from o in Outbox, where: o.sender_session_id == ^caller.session.id)

  defp inbox(session), do: Repo.all(from r in Inbox.Row, where: r.session_id == ^session.id)

  defp serve do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test,
        {:asked, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
         Jason.decode!(body)}
      )

      Req.Test.json(conn, %{"session_id" => nil, "ticket" => "work-1"})
    end)
  end

  defp from_annex(to, fields \\ %{}) do
    Messages.receive_remote(
      Map.merge(
        %{
          instance: "annex",
          domain: :work,
          message_id: "msg-" <> Ecto.UUID.generate(version: 7),
          to: to,
          text: "It is ready.",
          via: "messages.reply",
          sender_session_id: Ecto.UUID.generate(version: 7),
          sender_name: "Triage PM"
        },
        fields
      )
    )
  end

  defp worker!(pm, project, status) do
    ref = "adhoc-" <> Ecto.UUID.generate()

    session =
      ToolsHelpers.session!(pm,
        kind: :worker,
        ticket_ref: ref,
        project_id: project.id,
        status: status,
        end_reason: if(status == :ended, do: :finished),
        domain: :work
      )

    Ontic.WorkersHelpers.insert_worker!(%{
      ticket_ref: ref,
      session_id: session.id,
      project_id: project.id,
      status: :started,
      mode: :prompt,
      repo: "home/repo"
    })

    session
  end

  describe "a message of the other domain" do
    test "is refused at once, with the switch that opens its project, on any login", %{agent: pm} do
      for login <- [%{}, %{profile: "work", domain: :work}] do
        sender = caller(pm, login)
        assert {:error, why} = write(sender)

        assert why =~
                 "The link to annex is for work only, and this is not work, so the message stays here."

        assert why =~ "the switch \"#{@switch}\" on the project's page, in the card Autonomy."
        refute why =~ "personal"
        assert outbox(sender) == []
      end
    end

    test "names no switch when it comes from no project", %{seeded: s} do
      sender = caller(s.chief, %{kind: :helper})
      assert {:error, why} = write(sender)
      assert why =~ "so the message stays here."
      refute why =~ "switch"
      assert outbox(sender) == []
    end

    test "is refused for a helper by the session that asked it", %{agent: pm} do
      parent = ToolsHelpers.session!(pm)

      helper =
        caller(pm, %{
          kind: :helper,
          parent_session_id: parent.id,
          project_id: nil,
          profile: "work",
          domain: :work
        })

      assert {:error, why} = write(helper)
      assert why =~ @switch
    end

    test "works the other way round too", %{seeded: s} do
      link!(["personal"])
      assert {:error, why} = write(caller(s.pm), "annex/env-pm")
      assert why =~ "The link to annex is for personal only, and this is not personal"
      assert why =~ "Share with personal-only machines"
    end

    test "does not leave when the owner narrows the link while it waits", %{agent: pm} do
      serve()

      for leave <- [&Outbox.push/1, &Outbox.pending_for/1] do
        link!(["work", "personal"])
        sender = caller(pm)
        assert {:ok, _} = write(sender)
        assert [%{status: :queued, sender_domain: :personal}] = outbox(sender)

        link!(["work"])
        leave.("annex")
        assert [%{status: :failed, body: nil, last_error: why}] = outbox(sender)
        assert why =~ @switch
      end

      refute_received {:asked, _, _, _}
    end

    test "from a swarm or passed on for another machine keeps its domain, also from an open project",
         %{agent: pm, project: project} do
      open!(project)
      sender = caller(pm)

      row = %{
        sender_session_id: sender.session.id,
        sender_domain: :personal,
        target_instance: "annex"
      }

      alias Ontic.Messages.OneDomain

      for fields <- [%{via: "swarm"}, %{origin_instance: "sparebox"}] do
        message = Map.merge(row, fields)

        assert {:error, "annex takes no personal messages from homebox."} =
                 OneDomain.leave(message, [:work])

        assert {:ok, :work} = OneDomain.leave(%{message | sender_domain: :work}, [:work])
        assert {:ok, :personal} = OneDomain.leave(message, [:work, :personal])
      end
    end
  end

  describe "a project the owner opened" do
    test "writes under the link's key and gives no name of its own away", %{
      agent: pm,
      project: project
    } do
      serve()
      open!(project)
      sender = caller(pm)
      assert {:ok, _} = write(sender)
      Outbox.push("annex")

      assert_received {:asked, _, ["Bearer work-key"], body}
      refute inspect(body) =~ "Agent environment"
      refute inspect(body) =~ "personal"
      assert [%{status: :delivered}] = outbox(sender)
    end

    test "loses it when the owner closes it while a message waits", %{agent: pm, project: project} do
      serve()
      project = open!(project)
      sender = caller(pm)
      assert {:ok, _} = write(sender)
      {:ok, _} = Projects.update_autonomy(:owner, project, %{"linked_messages" => false})
      Outbox.push("annex")
      assert [%{status: :failed, last_error: why}] = outbox(sender)
      assert why =~ @switch
      refute_received {:asked, _, _, _}
    end

    test "hears the answer, and a closed one sounds like nobody", %{agent: pm, project: project} do
      session = ToolsHelpers.session!(pm)
      nobody = Ecto.UUID.generate(version: 7)

      for to <- [session.id, pm.slug, nobody] do
        said = "No agent or session goes by #{to}."
        assert {:error, ^said} = from_annex(to)
      end

      assert inbox(session) == []

      open!(project)
      assert {:ok, %{session_id: id}} = from_annex(session.id)
      assert id == session.id
      assert [%{by: :peer}] = inbox(session)
    end

    @tag spec: "ontic.tools.near_names"
    test "hears the nearest names it may read, and none of a closed project", c do
      {:ok, _} = Ontic.Threads.create(c.seeded.triage, %{title: "Nightly report"}, by: :owner)
      {:ok, _} = Ontic.Threads.create(c.project, %{title: "Nightly diary"}, by: :owner)
      assert {:error, said} = from_annex("nightly")

      assert said =~
               "No agent or session goes by nightly. Nearest: Nightly report (homebox/"

      refute said =~ "diary"

      # Nothing is guessed, also when one alone fits.
      assert {:error, "No agent or session goes by report nightly. Nearest: " <> _} =
               from_annex("report nightly")

      open!(c.project)
      assert {:error, said} = from_annex("nightly")
      assert said =~ "diary" and said =~ "report"
    end

    test "starts no ended worker for a message", %{seeded: s, project: project} do
      open!(project)
      ended = worker!(s.pm, project, :ended)

      for to <- [ended.id, ended.ticket_ref] do
        said = "#{to} is not running, and a message over this link does not start it."
        assert {:error, ^said} = from_annex(to)
      end

      assert [%{status: :ended}] =
               Repo.all(
                 from x in Ontic.Sessions.Session, where: x.ticket_ref == ^ended.ticket_ref
               )

      # A work project opened to a link for personal alone.
      link!(["personal"])
      ended = worker!(s.pm, open!(s.triage), :ended)
      said = "#{ended.id} is not running, and a message over this link does not start it."
      assert {:error, ^said} = from_annex(ended.id, %{domain: :personal})
    end

    test "is opened by the owner alone, never by an agent's own setting", %{
      agent: pm,
      project: project
    } do
      assert {:error, :owner_only} =
               Projects.update_autonomy({:agent, pm.id}, project, %{"linked_messages" => true})

      {:ok, _} = Agents.update_autonomy(:owner, pm, %{"linked_messages" => true})
      assert {:error, _} = write(caller(pm))
    end
  end

  describe "workers.message" do
    test "asks the same before anything leaves", %{agent: pm, project: project} do
      serve()
      args = %{"instance" => "annex", "ticket_ref" => "work-1", "text" => "Rebase it"}
      sender = caller(pm, %{profile: "work", domain: :work})

      assert {:error, why} = WorkerTools.call("workers.message", args, sender)
      assert why =~ @switch
      refute_received {:asked, _, _, _}

      open!(project)
      assert {:ok, _} = WorkerTools.call("workers.message", args, sender)
      assert_received {:asked, _, ["Bearer work-key"], %{"text" => "Rebase it"}}
    end
  end

  describe "what stays as it was" do
    test "a link for both domains carries both, each under its own key", %{seeded: s, agent: pm} do
      serve()
      link!(["work", "personal"])

      for {agent, key} <- [{pm, "Bearer personal-key"}, {s.pm, "Bearer work-key"}] do
        assert {:ok, _} = write(caller(agent))
        Outbox.push("annex")
        assert_received {:asked, _, [^key], _}
      end

      session = ToolsHelpers.session!(pm)
      assert {:ok, _} = from_annex(session.id, %{domain: :personal})
      assert {:cross_domain, :personal, "a personal project"} = from_annex(session.id)
    end

    test "agents on one machine write to each other across domains", %{seeded: s, agent: pm} do
      home = ToolsHelpers.session!(pm)
      work = ToolsHelpers.session!(s.pm)
      assert {:ok, _} = write(Context.for_session(home), work.id)
      assert {:ok, _} = write(Context.for_session(work), home.id)
      assert [_] = inbox(work)
      assert [_] = inbox(home)
    end
  end
end
