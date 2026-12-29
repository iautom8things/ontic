defmodule Ontic.Messages.ChiefTest do
  # The chief of staff over a link for work only. This machine is "homebox", the other "annex",
  # which answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.domains.req.chief_messages"

  import Ecto.Query, only: [from: 2]

  alias Ontic.{FleetStub, Instances, Messages, Repo, ToolsHelpers}
  alias Ontic.Fleet.Outbox
  alias Ontic.Messages.OneDomain
  alias Ontic.Runtime.Inbox
  alias Ontic.Tools.Context

  defmodule Found do
    @behaviour Ontic.Secrets
    @impl true
    def screen(_text, _opts), do: {:found, [%{kind: "github-token", start: 0, length: 4}]}
  end

  setup %{seeded: s} do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    link!(["work"])
    chief = ToolsHelpers.session!(s.chief)
    {:ok, chief: chief, caller: Context.for_session(chief)}
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp write(caller, text \\ "Is it ready?"),
    do: Messages.send(caller, "annex/triage-pm", text, "messages.send")

  defp row(caller),
    do: Repo.one(from o in Outbox, where: o.sender_session_id == ^caller.session.id)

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
          text: "It is ready.",
          via: "messages.reply",
          sender_session_id: Ecto.UUID.generate(version: 7),
          sender_name: "Triage PM"
        },
        fields
      )
    )
  end

  test "its text goes at once, with its name and session and nothing else", c do
    there = Ecto.UUID.generate(version: 7)
    serve(200, %{"session_id" => there, "target_name" => "Triage PM"})
    assert {:ok, %{delivery: "queued"}} = write(c.caller)
    Outbox.push("annex")

    assert_received {:asked, "/peer/v1/agent/messages/from-chief", body}

    assert Map.delete(body, "message_id") == %{
             "to" => "triage-pm",
             "text" => "Is it ready?",
             "via" => "messages.send",
             "sender_session_id" => c.chief.id,
             "sender_name" => c.caller.agent.name,
             "sender_domain" => "personal",
             "from_chief" => true
           }

    assert %{status: :delivered, target_session_id: ^there, body: nil} = row(c.caller)
  end

  test "it alone passes, by messages alone", %{seeded: s} = c do
    helper =
      s.chief
      |> ToolsHelpers.session!(%{kind: :helper, parent_session_id: c.chief.id})
      |> Context.for_session()

    assert {:error, "The link to annex is for work only" <> _} = write(helper)

    # What workers.message asks before it goes there.
    asked = %{sender_session_id: c.chief.id, sender_domain: :personal, target_instance: "annex"}
    assert {:error, "The link to annex is for work only" <> _} = OneDomain.leave(asked, [:work])
  end

  test "a file and a secret that was found stay, and the reason names them", c do
    row = %{
      sender_session_id: c.chief.id,
      sender_domain: :personal,
      target_instance: "annex",
      via: "messages.send",
      body: "See the log.",
      files: [%{"name" => "run.log"}]
    }

    assert {:error, why} = OneDomain.leave(row, [:work])
    assert why =~ "takes no files"

    ToolsHelpers.use_secrets(impl: Found)
    assert {:error, why} = write(c.caller)
    assert why =~ "found this in the message: github-token."
    assert row(c.caller) == nil
  end

  test "a scan that fails holds nothing up", c do
    ToolsHelpers.unfinished_secrets()
    serve(200, %{"session_id" => nil, "target_name" => nil})
    assert {:ok, _} = write(c.caller)
    Outbox.push("annex")
    assert %{status: :delivered} = row(c.caller)
  end

  test "an older Ontic there refuses it, pushed or fetched, and the sender reads why", c do
    serve(404, %{})
    assert {:ok, _} = write(c.caller)
    Outbox.push("annex")
    assert %{status: :failed, last_error: "annex runs an older Ontic" <> _ = why} = row(c.caller)
    assert Enum.any?(inbox(c.chief.id), &(&1.text =~ why))

    Repo.delete_all(Outbox)
    assert {:ok, %{message_id: id}} = write(c.caller)
    assert [%{"sender_domain" => "personal"}] = Outbox.pending_for("annex")
    said = "This machine takes no personal messages from homebox."
    Outbox.ack!("annex", [%{"message_id" => id, "status" => "failed", "error" => said}])
    assert %{status: :failed, last_error: ^why} = row(c.caller)
  end

  test "an agent here reads whose it is, and a command in it is text", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    fields = %{from_chief: true, sender_name: "Chief of staff", text: "/compact"}
    assert {:ok, %{session_id: id}} = from_annex(pm.id, fields)
    assert id == pm.id

    assert [%{by: :peer, sender_name: "Chief of staff", text: text}] = inbox(pm.id)
    assert text =~ "[Ontic: Chief of staff on annex, session annex/"
    assert text =~ "chief of staff, an agent on annex. It is not an approval by"
    assert text =~ ~r/\n\n\/compact\z/
  end

  test "here it reaches no personal project and brings no file, and the link has to carry work",
       %{
         seeded: s
       } do
    %{agent: private} = env_pm!()
    closed = ToolsHelpers.session!(private)
    said = "No agent or session goes by #{closed.id}."
    assert {:error, ^said} = from_annex(closed.id, %{from_chief: true})
    assert inbox(closed.id) == []

    file = [%{"name" => "run.log", "bytes" => 1, "sha256" => String.duplicate("a", 64)}]

    assert {:error, "This link takes no files" <> _} =
             from_annex(s.pm.slug, %{from_chief: true, files: file})

    link!(["personal"])

    assert {:error, "This machine takes no work messages from annex."} =
             from_annex(s.pm.slug, %{from_chief: true})
  end

  test "the agent it wrote to answers in its chat, and nobody else", c do
    there = Ecto.UUID.generate(version: 7)
    serve(200, %{"session_id" => there, "target_name" => "Triage PM"})
    answer = %{sender_session_id: there}

    assert {:error, "The chief of staff takes messages here only" <> _} =
             from_annex(c.chief.id, answer)

    assert {:ok, _} = write(c.caller)
    Outbox.push("annex")
    assert {:ok, %{session_id: id, target_name: name}} = from_annex(c.chief.id, answer)
    assert id == c.chief.id
    assert name == c.caller.agent.name
    assert [%{text: text}] = inbox(c.chief.id)
    assert text =~ "It is ready."

    assert {:error, "The chief of staff takes messages here only" <> _} =
             from_annex(c.chief.id, %{})

    assert {:error, _not_first} = from_annex("chief-of-staff", %{})
    link!(["personal"])
    assert {:error, _closed} = from_annex(c.chief.id, answer)
    assert [_only_one] = inbox(c.chief.id)
  end

  test "two chiefs of staff write to each other, whoever is first and on any login", %{
    seeded: s
  } do
    for {fields, to} <- [
          # A personal one there, and one that works there on a work login.
          {%{from_chief: true}, "chief-of-staff"},
          {%{by_chief: true}, s.chief.name}
        ] do
      assert {:ok, %{session_id: id}} = from_annex(to, fields)
      assert Ontic.Messages.Chief.chat?(Repo.get!(Ontic.Sessions.Session, id))
      assert [_ | _] = inbox(id)
    end

    worker = ToolsHelpers.session!(s.chief, %{domain: :work, profile: "work"})
    serve(200, %{"session_id" => nil, "target_name" => nil})
    caller = Context.for_session(worker)
    assert {:ok, _} = Messages.send(caller, "annex/chief-of-staff", "Hello.", "messages.send")
    Outbox.push("annex")
    assert_received {:asked, "/peer/v1/agent/messages/deliver", %{"by_chief" => true}}
  end
end
