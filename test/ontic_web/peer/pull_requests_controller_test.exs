defmodule OnticWeb.Peer.PullRequestsControllerTest do
  # What the owner's page on a linked machine reads of the pull requests watched here, and that
  # nothing of it is in the snapshot, which agents read.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.linked_pull_requests"

  alias Ontic.{FleetStub, Instances, Repo, ToolsHelpers}
  alias Ontic.PrWatcher.Watch

  setup do
    seeded = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    link!(["work"])
    seeded
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp ask(path, status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1" <> path, %{})
    |> json_response(status)
  end

  defp watch!(number, title, fields) do
    Repo.insert!(
      struct(
        Watch,
        Map.merge(
          %{
            repo_slug: "northwind/cedar",
            pr_number: number,
            target_kind: :worker,
            target_ref: "gone-#{number}",
            status: :active,
            checks_state: :failure,
            head_sha: "abc123",
            expires_at: DateTime.add(DateTime.utc_now(), 86_400),
            wake_on: Watch.default_wake_on(),
            details: %{
              "title" => title,
              "head_ref" => "fix/#{title}",
              "checks" => [
                %{
                  "name" => "lint-#{number}",
                  "state" => "failure",
                  "url" => "https://github.com/x"
                },
                %{"name" => "build", "state" => "success"}
              ]
            }
          },
          fields
        )
      )
    )
  end

  test "it tells the title, the branch and the failed checks, in the link's domain alone" do
    work = watch!(1, "Totals", %{domain: :work, error: "GitHub timeout"})
    watch!(2, "Holiday", %{domain: :personal})

    assert %{"pull_requests" => [told]} = ask("/operator/pr_watches")
    assert told["id"] == work.id
    assert %{"title" => "Totals", "head_ref" => "fix/Totals", "head_sha" => "abc123"} = told
    assert [%{"name" => "lint-1", "url" => "https://github.com/x"}] = told["failed"]
    assert told["error"] =~ "GitHub didn't answer"

    link!(["work", "personal"])
    assert %{"pull_requests" => [_, _]} = ask("/operator/pr_watches")
  end

  test "no agent gets it, by its own key or in the snapshot" do
    watch!(1, "Totals", %{domain: :work})
    ask("/operator/pr_watches", 403, "agent_work")

    snapshot = ask("/snapshot")
    assert [%{"pr_number" => 1}] = snapshot["pr_watches"]
    refute inspect(snapshot) =~ "Totals"
    refute inspect(snapshot) =~ "lint-1"
  end
end
