defmodule OnticWeb.Peer.DraftControllerTest do
  # The owner changes a waiting draft from another machine: only the version they read, only over a
  # link of the draft's own domain, and nothing is sent by it.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.attention.linked_draft_edit"

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Attention, FleetStub, Holds, Ledger, Projects, Repo}
  alias Ontic.Holds.{Draft, Hold}
  alias OnticWeb.Peer.OperatorController

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "operator-key")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    allow!(["work", "personal"])
  end

  defp allow!(domains) do
    path = Ontic.Instances.peers_path()
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  # A draft of a local mount, which needs no mcpd to change.
  defp draft!(name, domain, opts \\ []) do
    slug = String.downcase(name)
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})

    if opts[:linked?],
      do: {:ok, _} = Projects.update_autonomy(:owner, project, %{"linked_messages" => true})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name,
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: to_string(domain),
        permission: :ask
      })

    {:ok, thread} = Ontic.Threads.create(project, %{title: "Plan"}, by: :owner)
    thread |> Ecto.Changeset.change(agent_id: agent.id) |> Repo.update!()
    session = session!(agent, %{thread_id: thread.id})
    backend = opts[:backend] || "local"
    message = %{"kind" => "slack_message", "to" => "C1", "body" => "It ships " <> name}
    n = System.unique_integer([:positive]) + 900_000

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A draft", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :draft,
           backend: backend,
           status: Hold.initial_status(backend),
           tool: "slack_post_message",
           target: "#harbor",
           payload: opts[:payload] || message,
           agent_id: agent.id,
           session_id: session.id,
           project_id: project.id
         })}
      end)

    hold
  end

  defp call(method, hold, what, body \\ %{}, key \\ "operator-key") do
    conn =
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/json")
      |> dispatch(
        OnticWeb.AgentEndpoint,
        method,
        "/peer/v1/operator/approvals/draft/hold-#{hold.ref}/#{what}",
        if(method == :post, do: Jason.encode!(body))
      )

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp revise(hold, base, text, key \\ "operator-key"),
    do: call(:post, hold, "revise", %{"base" => base, "texts" => %{"body" => text}}, key)

  defp edits?(hold) do
    row = Attention.row(Attention.state(fleet: false), "hold-" <> hold.ref)
    OperatorController.detail(row)["signoff"]["edits"]
  end

  test "a change saves once, for the version they read, and the old texts are read apart" do
    hold = draft!("Kites", :work)
    assert edits?(hold)

    assert {200, %{"hold" => %{"revision" => 1, "payload" => %{"body" => "Friday."}}}} =
             revise(hold, 0, "Friday.")

    # The same request again, and one from a page that is behind.
    assert revise(hold, 0, "Friday.") == {409, %{"error" => "changed"}}
    assert revise(hold, 1, " ") == {409, %{"error" => "This text can't be empty."}}
    assert {422, _} = call(:post, hold, "revise", %{"base" => 1, "texts" => %{"body" => 5}})
    assert {422, _} = call(:post, hold, "revise", %{"texts" => %{"body" => "x"}})

    assert {200, %{"hold" => %{"revision" => 1}, "versions" => [first, second]}} =
             call(:get, hold, "versions")

    assert %{"n" => 0, "by" => "agent", "fields" => %{"body" => "It ships Kites"}} = first
    assert %{"n" => 1, "by" => "owner", "fields" => %{"body" => "Friday."}} = second

    assert %Hold{status: :pending, revision: 1} = Holds.get(hold.ref)
    assert [_, %{actor: "ontic-peer-annex"}] = Draft.versions(hold)
  end

  test "a Jira ticket's fields cross the link, each with its new text" do
    ticket = %{
      "kind" => "jira_create",
      "to" => "HARBOR",
      "issue_type" => "Task",
      "summary" => "Kites",
      "description" => "Old",
      "to_label" => "Harbor",
      "parent_key" => "HARBOR-1",
      "assignee" => "zuri",
      "labels" => ["sail"],
      "components" => ["dock"],
      "fields" => %{"priority" => "High"},
      "reason" => "They asked"
    }

    hold = draft!("Kites", :work, payload: ticket)

    body = %{"base" => 0, "texts" => %{"description" => "New"}}
    assert {200, %{"hold" => %{"payload" => payload}}} = call(:post, hold, "revise", body)
    assert %{"summary" => "Kites", "description" => "New"} = payload
    assert Map.take(payload, Map.keys(ticket)) == %{ticket | "description" => "New"}
  end

  test "a machine whose mcpd cannot withdraw a card says so and changes nothing" do
    hold = draft!("Kites", :work, backend: "mcpd")
    refute edits?(hold)
    assert {409, %{"error" => "mcpd on this machine" <> _}} = revise(hold, 0, "Friday.")
    assert Holds.get(hold.ref).revision == 0
  end

  @tag spec: "ontic.access.req.one_domain_link"
  test "a link for work changes drafts of work alone, also in a project that was opened to it" do
    [work, personal, opened] = [
      draft!("Kites", :work),
      draft!("Garden", :personal),
      draft!("Larkspur", :personal, linked?: true)
    ]

    allow!(["work"])
    assert {200, _} = revise(work, 0, "Friday.")

    for {hold, status} <- [{personal, 410}, {opened, 403}],
        {got, body} <- [revise(hold, 0, "Friday."), call(:get, hold, "versions")] do
      assert got == status
      refute inspect(body) =~ "It ships"
      assert Holds.get(hold.ref).revision == 0
    end

    row = Attention.row(Attention.state(fleet: false), "hold-" <> opened.ref)
    refute OperatorController.opened_detail(row)["signoff"]["edits"]
  end

  test "an agent's key changes and reads nothing" do
    hold = draft!("Kites", :work)
    assert {403, _} = revise(hold, 0, "Friday.", "work-key")
    assert {403, _} = call(:get, hold, "versions", %{}, "work-key")
    assert Holds.get(hold.ref).revision == 0
  end
end
