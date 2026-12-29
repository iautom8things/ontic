defmodule OnticWeb.Peer.EditControllerTest do
  # The owner's changes to a watch and a flow here, sent from another of their machines.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  alias Ontic.{Agents, FleetStub, Repo}
  alias Ontic.Flows.Run
  alias Ontic.PrWatcher.Watch

  setup do
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)

    File.write!(
      Ontic.Instances.peers_path(),
      Jason.encode!([
        %{name: "annex", ssh_target: "me@annex", ssh_key_path: "/k", allowed_domains: ["work"]}
      ])
    )

    File.chmod!(Ontic.Instances.peers_path(), 0o600)
  end

  defp send_edit(path, body, scope \\ :operator) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{scope}")
    |> put_req_header("content-type", "application/json")
    |> dispatch(OnticWeb.AgentEndpoint, :post, "/peer/v1/operator/" <> path, Jason.encode!(body))
  end

  defp watch!(domain) do
    Repo.insert!(%Watch{
      repo_slug: "northwind/cedar",
      pr_number: System.unique_integer([:positive]),
      domain: domain,
      target_kind: :agent,
      target_ref: Agents.get("triage-pm").id,
      status: :active,
      wake_on: Watch.default_wake_on(),
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    })
  end

  defp flow!(domain, status \\ :running),
    do: Repo.insert!(%Run{title: "Audit", mode: :sequential, status: status, domain: domain})

  @tag spec: "ontic.web.shell.req.linked_edits"
  test "wake triggers change in a domain the key serves, and nowhere else" do
    watch = watch!(:work)
    body = %{"watch_id" => watch.id, "wake_on" => ["checks_failed"]}

    assert send_edit("pr_watches/wake_on", body, :agent_work).status == 403
    assert Repo.reload!(watch).wake_on == watch.wake_on

    assert %{"wake_on" => ["checks_failed"]} =
             json_response(send_edit("pr_watches/wake_on", body), 200)

    assert Repo.reload!(watch).wake_on == ["checks_failed"]

    personal = watch!(:personal)
    outside = send_edit("pr_watches/wake_on", %{body | "watch_id" => personal.id})
    assert Repo.reload!(personal).wake_on == personal.wake_on

    assert %{"error" => _} =
             json_response(send_edit("pr_watches/wake_on", %{body | "wake_on" => ["noon"]}), 422)

    # One of the other domain reads as one that is not here.
    nowhere = send_edit("pr_watches/wake_on", %{body | "watch_id" => Ecto.UUID.generate()})
    assert {outside.status, outside.resp_body} == {409, nowhere.resp_body}
  end

  @tag spec: "ontic.web.shell.req.linked_edits"
  test "a flow is cancelled once, and one that is over is refused" do
    flow = flow!(:work)

    assert %{"status" => "cancelled"} =
             json_response(send_edit("flows/cancel", %{"flow_id" => flow.id}), 200)

    assert Repo.reload!(flow).status == :cancelled

    over = flow!(:work, :completed)

    assert json_response(send_edit("flows/cancel", %{"flow_id" => over.id}), 409) ==
             %{"error" => "That flow already finished."}

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Garden", slug: "garden-edit", domain: :personal})

    in_personal = flow!(:work) |> Ecto.Changeset.change(project_id: project.id) |> Repo.update!()

    # Work by its own word, and started by an agent that no link for one domain sees.
    chief = Ontic.ToolsHelpers.session!(Agents.get("chief-of-staff"), %{domain: :work})

    from_chief =
      flow!(:work) |> Ecto.Changeset.change(parent_session_id: chief.id) |> Repo.update!()

    for hidden <- [flow!(:personal), flow!(nil), in_personal, from_chief] do
      assert json_response(send_edit("flows/cancel", %{"flow_id" => hidden.id}), 409) ==
               %{"error" => "That flow is gone."}

      assert Repo.reload!(hidden).status == :running
    end
  end
end
