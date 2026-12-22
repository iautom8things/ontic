defmodule Ontic.Holds.AllowanceOwnerTest do
  # Who may spend a one-time allowance (ontic.runtime.floor.allowance_owner).
  # Workers share the worker template and helpers the helper template, so
  # the agent id alone never says whose approval it was. Every session here
  # sends the same call from the same cwd, so each digest matches.
  use Ontic.RuntimeCase, async: true

  @moduletag :holds

  alias Ontic.{Agents, Holds, Repo}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows

  @command "rm -rf /Users/example/dev/home/other/tmp"

  defp gate(id), do: Gate.check(Rows.get(id), %{tool: "Bash", command: @command, cwd: "/tmp"})

  defp approved!(id) do
    assert {:hold, text} = gate(id)
    [_, ref] = Regex.run(~r/hold (h-\d+)\./, text)
    {:ok, hold} = Holds.approve(:owner, Holds.get(ref))
    hold
  end

  defp worker!(s, ticket) do
    worktree = Ontic.TestTmp.dir!("wt-" <> ticket)
    start!(s.worker, kind: :worker, ticket_ref: ticket, worktree: worktree, permission: :ask)
  end

  defp helper!(s, parent),
    do:
      start!(Agents.get("helper"),
        kind: :helper,
        project: s.triage,
        parent_session_id: parent,
        permission: :ask
      )

  defp spent?(hold), do: Holds.get(hold.id).used_at != nil

  @tag spec: "ontic.runtime.floor.allowance_owner"
  @tag spec: "ontic.runtime.floor.scenario.allowance_stays_with_its_owner"
  test "workers and helpers cannot spend each other's approvals, while the owner's ticket or session can",
       %{seeded: s} do
    a = worker!(s, "bw-a")
    b = worker!(s, "bw-b")
    worker_hold = approved!(a)

    assert {:hold, _} = gate(b)
    refute spent?(worker_hold)

    later_on_a = %{Rows.get(a) | session_id: Ecto.UUID.generate(version: 7)}
    assert {:ok, %Hold{id: id}} = Holds.use_allowance(later_on_a, worker_hold.digest)
    assert id == worker_hold.id

    pm = start!(s.pm, permission: :ask)
    ha = helper!(s, pm)
    hb = helper!(s, pm)
    helper_hold = approved!(ha)

    assert {:hold, _} = gate(hb)
    refute spent?(helper_hold)
    assert gate(ha) == {:allow, nil}
    assert spent?(helper_hold)
  end

  @tag spec: "ontic.runtime.floor.one_time_allowance"
  test "a new profile restriction prevents spending a previously approved allowance", %{seeded: s} do
    id = start!(s.pm, permission: :ask)
    hold = approved!(id)
    session = Repo.get!(Ontic.Sessions.Session, id)
    restriction = "deny profile #{session.harness}/#{session.profile}"

    assert {:ok, %{fact: rule}} =
             Ontic.Ontology.capture_agreement(:owner, s.triage, "Change access", restriction, %{})

    assert :none = Holds.use_allowance(Rows.get(id), hold.digest)
    refute spent?(hold)
    assert {:ok, _} = Ontic.Ontology.revise_agreement(:owner, rule, :retire)
    assert {:ok, used} = Holds.use_allowance(Rows.get(id), hold.digest)
    assert used.id == hold.id
    assert spent?(hold)
  end
end
