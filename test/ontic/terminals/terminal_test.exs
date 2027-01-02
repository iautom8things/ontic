defmodule Ontic.Terminals.TerminalTest do
  use Ontic.DataCase, async: true

  alias Ontic.Terminals.Terminal
  alias Ontic.Threads.Thread

  @moduletag :runtime

  setup do
    agent = Repo.one!(from a in Ontic.Agents.Agent, where: a.slug == "triage-pm")
    row = %Thread{agent_id: agent.id, harness: :claude, profile: "work", permission: :ask}
    %{thread: Repo.insert!(row)}
  end

  defp attrs(thread, origin),
    do: %{
      thread_id: thread.id,
      domain: :work,
      backend: "fake",
      backend_ref: %{"block" => "b1"},
      origin: origin
    }

  @tag spec: "ontic.terminals.rows"
  test "who opened a terminal decides what an agent may do there first", %{thread: thread} do
    for {origin, access} <- [human: :private, run_in_terminal: :read, agent: :type] do
      attrs = thread |> attrs(origin) |> Map.put(:access, :type)
      # Written without a change of the ledger, which an audited table refuses.
      terminal = attrs |> Terminal.new() |> Repo.insert!()
      row = Repo.get!(Terminal, terminal.id)
      assert %{access: ^access, tainted_after_auth: false} = row
      assert row.backend_ref == %{"block" => "b1"}
    end
  end

  @tag spec: "ontic.terminals.native_app"
  test "only a backend with an app of its own shows a terminal there", %{thread: thread} do
    backends = [{"fake", Ontic.FakeTerminals}, {"tmux", Ontic.Terminals.Backend.Tmux}]
    Ontic.TestEnv.put(Ontic.Terminals, backends: backends)
    attrs = %{origin: :human, cwd: "/work/app"}
    {:ok, terminal} = Ontic.Terminals.create("thread:" <> thread.id, :work, attrs)

    assert Ontic.Terminals.native?(terminal)
    assert :ok = Ontic.Terminals.open_native(terminal)
    refute Ontic.Terminals.native?(%{terminal | backend: "tmux"})
    refute Ontic.Terminals.native?(%{terminal | backend: "unknown"})
  end

  @tag spec: "ontic.terminals.rows"
  test "a terminal keeps the id its backend got as a key, and leaves with its thread", %{
    thread: thread
  } do
    id = Ecto.UUID.generate(version: 7)
    assert Repo.insert!(Terminal.new(Map.put(attrs(thread, :human), :id, id))).id == id
    Repo.delete!(thread)
    refute Repo.get(Terminal, id)
  end
end
