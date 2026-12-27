defmodule OnticWeb.Peer.ThreadTabsTest do
  # Ledger and Context for another of the owner's machines: only the operator key reads
  # them, only rows of the domains it may see, and a button runs only on a row it sees.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.linked_tabs"

  alias Ontic.{FleetStub, Repo}
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Promise
  alias OnticWeb.ThreadLive.Thread

  setup do
    s = Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.write_key!("homebox", "operator-key")
    FleetStub.write_key!("homebox", "work-key", :agent_work)

    own = Thread.domain(Thread.load("triage-pm"))
    other = if own == :work, do: :personal, else: :work
    %{s: s, own: own, other: other, mine: watch!(s, own), theirs: watch!(s, other)}
  end

  defp watch!(s, domain),
    do:
      Repo.insert!(%Watch{
        domain: domain,
        kind: :interval,
        status: :active,
        target_type: :agent,
        target_id: s.pm.id,
        interval_seconds: 300,
        next_run_at: DateTime.utc_now(),
        dedupe_key: to_string(domain),
        label: "Watch #{domain}"
      })

  defp call(key, method, path, params \\ %{}) do
    build_conn()
    |> put_req_header("x-ontic-peer", "homebox")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/operator/threads/" <> path, params)
  end

  defp grant!(domains) do
    Ontic.TestEnv.put(Ontic.Instances.Config, name: "receiver")
    path = Ontic.Instances.peers_path()
    peer = %{name: "homebox", ssh_target: "me@homebox", allowed_domains: domains}
    File.write!(path, Jason.encode!([peer]))
    File.chmod!(path, 0o600)
  end

  defp watches(domains) do
    grant!(domains)
    json = call("operator-key", :get, "triage-pm/ledger") |> json_response(200)
    for watch <- json["guard"]["watches"], do: watch["id"]
  end

  test "a key reads a thread of its domains, with the rows of those domains alone", c do
    for tab <- ~w(ledger context) do
      grant!([:work, :personal])
      assert call("work-key", :get, "triage-pm/" <> tab).status == 403
      assert call("operator-key", :get, "no-such-agent/" <> tab).status == 404
      grant!([c.other])
      assert call("operator-key", :get, "triage-pm/" <> tab).status == 403
    end

    assert Enum.sort(watches([:work, :personal])) == Enum.sort([c.mine.id, c.theirs.id])
    assert watches([c.own]) == [c.mine.id]

    context = call("operator-key", :get, "triage-pm/context") |> json_response(200)
    refute c.theirs.id in Enum.map(context["watches"], & &1["id"])
  end

  test "a button runs on a row the other machine sees, and on no other", c do
    grant!([c.own])
    act = &call("operator-key", :post, "triage-pm/act/inspector", %{"do" => &1, "id" => &2})

    assert json_response(act.("stop", c.theirs.id), 422)["error"] == "That is no longer open."
    assert Repo.reload!(c.theirs).status == :active
    assert act.("stop", c.mine.id).status == 200
    assert Repo.reload!(c.mine).status == :cancelled
    assert act.("stop", c.mine.id).status == 422
    assert act.("sweep", c.mine.id).status == 422

    promise =
      Repo.insert!(%Promise{
        agent_id: c.s.pm.id,
        domain: c.own,
        summary: "Tell the crew",
        status: :open,
        wake_trigger: :manual
      })

    assert json_response(act.("done", promise.id), 200) == %{"said" => "Marked done."}
    assert Repo.reload!(promise).status == :done
  end

  test "the page names the tabs it answers and whom a pull request wakes", c do
    grant!([:work, :personal])
    thread = (call("operator-key", :get, "triage-pm") |> json_response(200))["thread"]
    assert "ledger" in thread["takes"] and "context" in thread["takes"]
    assert thread["watch"] == "agent:" <> c.s.pm.id
  end
end
