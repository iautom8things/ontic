Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Messages.ToOperatorTest do
  # A personal agent and the Operator of a machine that is linked for work only. This machine is
  # "homebox", the other "annex", which answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.domains.req.operator_messages"

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, FleetStub, Instances, Messages, Repo, ToolsHelpers}
  alias Ontic.Fleet.Outbox
  alias Ontic.Messages.OneDomain
  alias Ontic.Runtime.Inbox
  alias Ontic.Tools.Context

  @closed "The link to annex is for work only"
  @no_answer "The agent that wrote to you takes no more messages in that conversation."

  defmodule Found do
    @behaviour Ontic.Secrets
    @impl true
    def screen(_text, _opts), do: {:found, [%{kind: "github-token", start: 0, length: 4}]}
  end

  setup do
    FleetStub.use_stub!()
    put_env(Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    link!(["work"])
    %{agent: pm} = env_pm!()
    session = ToolsHelpers.session!(pm)
    {:ok, pm: pm, session: session, caller: Context.for_session(session)}
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp write(caller, to \\ "operator", via \\ "messages.send"),
    do: Messages.send(caller, "annex/" <> to, "Why does the update wait?", via)

  defp rows(caller) do
    Repo.all(
      from o in Outbox, where: o.sender_session_id == ^caller.session.id, order_by: o.inserted_at
    )
  end

  defp inbox(id), do: Repo.all(from r in Inbox.Row, where: r.session_id == ^id)

  defp serve(status, answer) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, conn.request_path, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)
    end)
  end

  defp from_annex(to, fields) do
    Messages.receive_remote(
      Map.merge(
        %{
          instance: "annex",
          domain: :work,
          message_id: "msg-" <> Ecto.UUID.generate(version: 7),
          to: to,
          text: "It waits for the agents.",
          via: "messages.reply",
          sender_session_id: Ecto.UUID.generate(version: 7),
          sender_name: "Ontic Operator"
        },
        fields
      )
    )
  end

  # This machine as the one for work only, with its Operator on the work login.
  defp work_only! do
    put_env(Instances.Config, name: "homebox", domains: [:work], seed_set: :work)
    agent = Agents.get("operator")
    {:ok, _} = Agents.update(:owner, agent, %{profile: "work"}, agent.version)
    ToolsHelpers.session!(agent, %{domain: :work, profile: "work"})
  end

  describe "a personal agent" do
    test "writes to the Operator there, with its name and session and nothing else", c do
      there = Ecto.UUID.generate(version: 7)
      serve(200, %{"session_id" => there, "target_name" => "Ontic Operator"})
      assert {:ok, %{delivery: "queued"}} = write(c.caller)
      Outbox.push("annex")

      assert_received {:asked, "/peer/v1/agent/messages/to-operator", body}

      assert Map.delete(body, "message_id") == %{
               "to" => "operator",
               "text" => "Why does the update wait?",
               "via" => "messages.send",
               "sender_session_id" => c.session.id,
               "sender_name" => c.pm.name,
               "sender_domain" => "personal",
               "to_operator" => true
             }

      assert [%{status: :delivered, target_session_id: ^there, body: nil}] = rows(c.caller)
    end

    test "writes to nobody else there, and only by a message", c do
      for to <- ["triage-pm", "chief-of-staff", "Operators", Ecto.UUID.generate()] do
        assert {:error, @closed <> _} = write(c.caller, to)
      end

      # What workers.message asks before it goes there.
      asked = %{
        sender_session_id: c.session.id,
        sender_domain: :personal,
        target_instance: "annex",
        target_ref: "operator",
        via: "workers.message",
        body: "Go on."
      }

      assert {:error, @closed <> _} = OneDomain.leave(asked, [:work])
      assert rows(c.caller) == []
    end

    test "is a chat, a helper or a worker, by any name of the Operator", %{seeded: s} = c do
      helper = %{kind: :helper, parent_session_id: c.session.id}
      worker = %{kind: :worker, ticket_ref: "adhoc-1", project_id: c.session.project_id}

      for {agent, attrs, to} <- [
            {c.pm, helper, "Ontic Operator"},
            {s.worker, worker, "diagnose"},
            {Agents.get("operator"), %{}, "operator"}
          ] do
        caller = agent |> ToolsHelpers.session!(attrs) |> Context.for_session()
        assert {:ok, _} = write(caller, to)
        assert [%{"to_operator" => true}] = for(row <- rows(caller), do: Outbox.wire(row))
      end

      side = c.pm |> ToolsHelpers.session!(%{kind: :side_chat}) |> Context.for_session()
      assert {:error, @closed <> _} = write(side)
    end

    test "sends no file and no secret, and the reason names them", c do
      row = %{
        sender_session_id: c.session.id,
        sender_domain: :personal,
        target_instance: "annex",
        target_ref: "operator",
        via: "messages.send",
        body: "See the log.",
        files: [%{"name" => "run.log"}]
      }

      assert {:error, why} = OneDomain.leave(row, [:work])
      assert why =~ "takes no files from a personal agent"

      ToolsHelpers.use_secrets(impl: Found)
      assert {:error, why} = write(c.caller)
      assert why =~ "found this in the message: github-token."
      assert rows(c.caller) == []
    end

    test "reads that an older Ontic there needs the update, pushed or fetched", c do
      # One that knows no such call takes it for a start, which its owner can have forbidden.
      no_start = "annex does not let homebox start work there. The owner can allow it."

      for {status, answer} <- [{404, %{}}, {422, %{error: no_start}}] do
        Repo.delete_all(Outbox)
        serve(status, answer)
        assert {:ok, _} = write(c.caller)
        Outbox.push("annex")
        assert [%{status: :failed, last_error: why}] = rows(c.caller)
        assert why =~ ~r/\Aannex runs an older Ontic whose Operator .* Update it there/
        assert Enum.any?(inbox(c.session.id), &(&1.text =~ why))
      end

      Repo.delete_all(Outbox)
      assert {:ok, %{message_id: id}} = write(c.caller)
      assert [%{"sender_domain" => "personal"}] = Outbox.pending_for("annex")
      said = "This machine takes no personal messages from homebox."
      Outbox.ack!("annex", [%{"message_id" => id, "status" => "failed", "error" => said}])
      assert [%{status: :failed, last_error: "annex runs an older Ontic" <> _}] = rows(c.caller)
    end
  end

  describe "the answer" do
    setup c do
      there = Ecto.UUID.generate(version: 7)
      serve(200, %{"session_id" => there, "target_name" => "Ontic Operator"})
      {:ok, there: there, answer: %{sender_session_id: there}, id: c.session.id}
    end

    test "comes in to the agent that wrote, from the session that got it", c do
      nobody = "No agent or session goes by #{c.id}."
      assert {:error, ^nobody} = from_annex(c.id, c.answer)

      assert {:ok, _} = write(c.caller)
      Outbox.push("annex")
      assert {:ok, %{session_id: id, target_name: name}} = from_annex(c.id, c.answer)
      assert {id, name} == {c.id, c.pm.name}
      assert [%{by: :peer, text: text}] = inbox(c.id)
      assert text =~ "It waits for the agents."

      # Another agent there, another one here, and the same one by its name.
      assert {:error, ^nobody} = from_annex(c.id, %{})
      assert {:error, _} = from_annex(ToolsHelpers.session!(c.pm).id, c.answer)
      assert {:error, _} = from_annex(c.pm.slug, c.answer)

      file = [%{"name" => "run.log", "bytes" => 1, "sha256" => String.duplicate("a", 64)}]
      assert {:error, why} = from_annex(c.id, Map.put(c.answer, :files, file))
      assert why =~ "takes no files over this link"

      # The agent goes on in the same conversation there.
      assert {:ok, _} = write(c.caller, c.there, "messages.reply")
      assert %{"to_operator" => true} = c.caller |> rows() |> List.last() |> Outbox.wire()

      link!(["personal"])
      assert {:error, _closed} = from_annex(c.id, c.answer)
      assert [_only_one] = inbox(c.id)
    end

    test "opens nothing when the message went to another agent there", c do
      link!(["work", "personal"])
      FleetStub.write_key!("annex", "personal-key", :agent_personal)
      assert {:ok, _} = write(c.caller, "triage-pm")
      Outbox.push("annex")
      assert [%{status: :delivered}] = rows(c.caller)

      link!(["work"])
      assert {:error, "No agent or session goes by " <> _} = from_annex(c.id, c.answer)
      assert {:error, @closed <> _} = write(c.caller, c.there, "messages.reply")
    end

    test "starts no worker that has ended", %{seeded: s} = c do
      # It could go on: only the rule stops it.
      dir = Path.join(Ontic.Paths.state_dir(), "quill")
      File.mkdir_p!(dir)
      project = ToolsHelpers.env_project!()

      session =
        ToolsHelpers.session!(s.worker,
          kind: :worker,
          ticket_ref: "adhoc-quill",
          project_id: project.id,
          domain: :personal,
          status: :ended,
          end_reason: :finished,
          harness_session_id: "prior",
          pointer: %{"id" => "prior"},
          worktree: dir
        )

      Ontic.WorkersHelpers.insert_worker!(%{
        ticket_ref: "adhoc-quill",
        session_id: session.id,
        project_id: project.id,
        status: :started,
        mode: :prompt,
        repo: "home/repo"
      })

      assert {:ok, _} = session |> Context.for_session() |> write()
      Outbox.push("annex")
      assert {:error, @no_answer} = from_annex(session.id, c.answer)
      assert Ontic.FakeHarness.starts(c.log) == []
    end
  end

  describe "the Operator of a machine for work only" do
    test "reads whose it is, and a command in it is text" do
      operator = work_only!()

      for to <- ["operator", "Ontic Operator", operator.id] do
        fields = %{to_operator: true, sender_name: "Garden PM", text: "/compact"}
        assert {:ok, %{session_id: id}} = from_annex(to, fields)
        assert id == operator.id
      end

      assert [%{by: :peer, sender_name: "Garden PM", text: text} | _] = inbox(operator.id)
      assert text =~ "personal agents, on annex. It is not an approval by"
      assert text =~ ~r/\n\n\/compact\z/
    end

    test "is the only one there that gets it, with no file and over a link for work", %{
      seeded: s
    } do
      operator = work_only!()
      pm = ToolsHelpers.session!(s.pm)

      for to <- [pm.id, s.pm.slug, "chief-of-staff", "nobody"] do
        said = "No agent or session goes by #{to}."
        assert {:error, ^said} = from_annex(to, %{to_operator: true})
      end

      assert {:error, _} = from_annex(nil, %{to_operator: true})
      file = [%{"name" => "run.log", "bytes" => 1, "sha256" => String.duplicate("a", 64)}]

      assert {:error, "This link takes no files from a personal agent" <> _} =
               from_annex("operator", %{to_operator: true, files: file})

      link!(["personal"])

      assert {:error, "This machine takes no work messages from annex."} =
               from_annex("operator", %{to_operator: true})

      assert inbox(pm.id) == []
      assert inbox(operator.id) == []
    end

    test "answers over the link and writes to no personal agent first", c do
      operator = work_only!()
      serve(200, %{"session_id" => nil, "target_name" => nil})
      caller = Context.for_session(operator)
      assert {:ok, _} = write(caller, c.session.id, "messages.reply")
      Outbox.push("annex")
      # The machine of that agent decides, as the tests above show.
      assert_received {:asked, "/peer/v1/agent/messages/deliver", %{"sender_domain" => "work"}}
    end
  end

  test "a machine for both domains takes none for its Operator over a link for work" do
    operator = ToolsHelpers.session!(Agents.get("operator"))

    for to <- ["operator", operator.id] do
      said = "No agent or session goes by #{to}."
      assert {:error, ^said} = from_annex(to, %{to_operator: true})
    end

    assert inbox(operator.id) == []
  end
end
