defmodule Ontic.Ledger.RemoteAgentTest do
  # An agent on another of the owner's machines as a ledger actor: what its
  # change stores, the constraint Postgres holds, and the secret screen.
  use Ontic.DataCase, async: true

  @moduletag :ledger

  import Ontic.ToolsHelpers, only: [use_secrets: 1]

  alias Ontic.Ledger
  alias Ontic.Ledger.Change

  @session "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11"

  @tag spec: "ontic.ledger.remote_agent_actor"
  test "a remote agent's change stores peer, agent, and session, validates domain, and screens reason" do
    actor = {:remote_agent, "annex", "triage-pm", @session, :work}

    assert {:ok, {change, :done}} =
             Ledger.transact(actor, "Started a worker on bw-1", fn _ -> {:ok, :done} end)

    stored = Repo.get!(Change, change.id)

    assert {stored.actor_kind, stored.actor_id, stored.session_id, stored.turn_seq} ==
             {:remote_agent, "annex/triage-pm", @session, nil}

    assert Ledger.who(stored) == "remote_agent:annex/triage-pm"
    assert Change.remote_agent(stored.actor_id) == "triage-pm on annex"

    # One that its machine did not name.
    for id <- ["annex/", "annex/agent"],
        do: assert(Change.remote_agent(id) == "An agent on annex")

    assert Change.remote_agent(nil) == "An agent on another machine"

    assert Change.new({:remote_agent, "annex", "triage-pm", "s-1", :personal}, "why").session_id ==
             nil

    assert_raise ArgumentError, fn ->
      Change.new({:remote_agent, "annex", "triage-pm", @session, :all}, "why")
    end

    use_secrets(impl: Ontic.FoundSecrets)

    assert {:ok, {redacted, :done}} =
             Ledger.transact(actor, "Use ghp_abc to push", fn _ -> {:ok, :done} end)

    stored_redacted = Repo.get!(Change, redacted.id)
    assert stored_redacted.redacted_fields == ["changes.reason"]
    refute stored_redacted.reason =~ "ghp_"
  end
end
