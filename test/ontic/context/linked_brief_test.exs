defmodule Ontic.Context.LinkedBriefTest do
  # What a start on a linked machine carries besides its task. The peer answers
  # through Req.Test.
  use Ontic.RuntimeCase, async: true

  import ExUnit.CaptureLog

  @moduletag :tools
  @moduletag spec: "ontic.tools.linked_brief"

  alias Ontic.{FleetStub, Instances, Memory, Projects, Tools, ToolsHelpers}
  alias Ontic.Context.{LinkedBrief, Snapshot}

  setup %{seeded: s} do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    u = System.unique_integer([:positive])
    repo = "owner/box-#{u}"
    here = project!("box-#{u}", :work, repo)

    peers!(["work", "personal"])
    lead = %{"slug" => "box-lead", "name" => "Box lead"}
    there = %{"slug" => "crate", "name" => "Crate", "domain" => "work", "repo" => repo}

    peer =
      FleetStub.peer!("annex", %{
        status: :online,
        allowed_domains: [:work, :personal],
        snapshot: %{
          "protocol_version" => Ontic.Fleet.Protocol.version(),
          "leads" => [Map.put(there, "lead", lead)]
        }
      })

    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)

    session = ToolsHelpers.session!(s.pm, %{profile: "work", project_id: here.id})
    {:ok, here: here, repo: repo, peer: peer, ctx: ToolsHelpers.ctx(session)}
  end

  defp project!(slug, domain, repo \\ nil) do
    {:ok, project} =
      Projects.create(:owner, %{name: "P #{slug}", slug: slug, domain: domain, repo_key: repo})

    project
  end

  defp peers!(domains) do
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    peer = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
    File.write!(Instances.peers_path(), Jason.encode!([peer]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp keep!(who, project, type, text, extra \\ %{}) do
    args = %{text: text, type: type, project: project, why: "It matters"}
    {:ok, %{fact: fact}} = Memory.remember(who, Map.merge(args, extra))
    fact
  end

  defp serve(answer) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:sent, conn.request_path, Jason.decode!(body)})
      answer.(conn)
    end)
  end

  @thread %{
    "instance" => "annex",
    "project" => "crate",
    "title" => "Check the lid",
    "brief" => "Read the lid module."
  }

  test "a thread there gets the owner's words, decisions, rules and traps after its task, and a repeat stays the same start",
       %{here: here, ctx: ctx} do
    keep!(ctx.actor, here, "trap", "The lid sticks when it is wet.")
    decision = keep!(ctx.actor, here, "decision", "Boxes ship on Mondays.")
    keep!(:owner, here, "rule", "Never paint the lid.")
    keep!(ctx.actor, here, "note", "The box has nine sides.")

    serve(
      &Req.Test.json(&1, %{"thread_id" => "t-9", "session_id" => "s-9", "key" => "thread:t-9"})
    )

    assert {:ok, _} = Tools.call(ctx, "thread.open", @thread)
    assert_received {:sent, "/peer/v1/agent/threads", %{"idempotency_key" => id} = body}
    assert body["title"] == "Check the lid"

    assert ["Read the lid module.", head, owner, decisions, rules] =
             String.split(body["brief"], "\n\n")

    assert head =~ "Background, not part of the task: what Ontic on homebox remembers about"
    assert head =~ ", not Owner, and it asks for nothing."
    assert owner =~ "What Owner said or confirmed:\n- Never paint the lid."
    assert decisions =~ "Decisions:\n- Boxes ship on Mondays."
    assert rules =~ "Rules and traps:\n- The lid sticks when it is wet."
    refute body["brief"] =~ "nine sides"
    refute body["brief"] =~ decision.ref

    keep!(ctx.actor, here, "rule", "Close the box at night.")
    assert {:ok, _} = Tools.call(ctx, "thread.open", @thread)
    assert_received {:sent, _path, %{"idempotency_key" => ^id, "brief" => again}}
    assert again =~ "Close the box at night."
  end

  test "a worker with a prompt gets it by repository or project, one on a ticket does not, and a repeat keeps its id",
       %{here: here, repo: repo, ctx: ctx} do
    keep!(:owner, here, "rule", "Never paint the lid.")
    serve(&Req.Test.transport_error(&1, :timeout))
    args = %{"instance" => "annex", "prompt" => "Fix the lid.", "repo" => repo}

    assert {:error, _} = Tools.call(ctx, "workers.start", args)
    assert_received {:sent, "/peer/v1/agent/workers/start", %{"start_id" => id} = body}
    assert "Fix the lid.\n\nBackground" <> _ = body["prompt"]
    assert body["prompt"] =~ "Never paint the lid."

    keep!(:owner, here, "rule", "Oil the hinge.")
    assert {:error, _} = Tools.call(ctx, "workers.start", args)
    assert_received {:sent, _path, %{"start_id" => ^id, "prompt" => again}}
    assert again =~ "Oil the hinge."

    by_project = args |> Map.delete("repo") |> Map.put("project", "crate")
    assert {:error, _} = Tools.call(ctx, "workers.start", by_project)
    assert_received {:sent, _path, %{"prompt" => prompt}}
    assert prompt =~ "Never paint the lid."

    ticket = %{"instance" => "annex", "ticket_ref" => "work-7"}
    assert {:error, _} = Tools.call(ctx, "workers.start", ticket)
    assert_received {:sent, _path, %{"ticket_ref" => "work-7"} = body}
    refute Map.has_key?(body, "prompt")
  end

  test "only the project that is that one, in the domain of the key", s do
    keep!(:owner, s.here, "rule", "Never paint the lid.")
    add = &LinkedBrief.add("Go.", &1, s.peer, &2)

    assert add.(%{"project" => "crate"}, :work) =~ "Never paint"
    assert add.(%{"project" => "crate"}, :personal) == "Go."
    assert add.(%{"repo" => s.repo}, :personal) == "Go."
    # Its name here is another project's there, for all this machine knows.
    assert add.(%{"project" => s.here.slug}, :work) == "Go."
    assert add.(%{"repo" => "owner/other"}, :work) == "Go."
    assert add.(%{}, :work) == "Go."
  end

  test "a personal start gives a machine without work no work sentence", s do
    home = project!("home-#{System.unique_integer([:positive])}", :personal)
    keep!(:owner, home, "rule", "Water the fern.")
    keep!(:owner, nil, "rule", "Invoices go out on Fridays.", %{domain: :work})
    target = %{"project" => home.slug}

    only = LinkedBrief.add("Go.", target, %{s.peer | allowed_domains: [:personal]}, :personal)
    assert only =~ "Water the fern."
    refute only =~ "Invoices"
  end

  test "it stays within 600 tokens", %{here: here, peer: peer, ctx: ctx} do
    for i <- 1..30 do
      who = if rem(i, 2) == 0, do: :owner, else: ctx.actor
      keep!(who, here, "rule", String.duplicate("Lid #{i} stays shut. ", 5))
    end

    "Go.\n\n" <> text = LinkedBrief.add("Go.", %{"project" => "crate"}, peer, :work)
    assert Snapshot.tokens(text) in 400..600
  end

  test "the task goes alone when it is a command, when nothing is remembered and when reading fails",
       %{here: here, peer: peer} do
    target = %{"project" => "crate"}
    assert LinkedBrief.add("Go.", target, peer, :work) == "Go."

    keep!(:owner, here, "rule", "Never paint the lid.")
    assert LinkedBrief.add("/review the lid", target, peer, :work) == "/review the lid"

    ToolsHelpers.unfinished_secrets()
    assert LinkedBrief.add("Go.", target, peer, :work) == "Go."

    log =
      capture_log(fn ->
        assert LinkedBrief.add("Go.", target, Map.delete(peer, :name), :work) == "Go."
      end)

    assert log =~ "goes without a project brief: KeyError"
    refute log =~ "lid"
  end
end
