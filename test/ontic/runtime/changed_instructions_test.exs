defmodule Ontic.Runtime.ChangedInstructionsTest do
  # An agent whose instructions changed reads them in a conversation it resumes
  # (ontic.runtime.session.req.changed_instructions).
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, FakeHarness, Repo, Runtime}
  alias Ontic.Sessions.Session

  @heading "## Your instructions changed"

  # An agent of its own, so no other test waits for the row it changes.
  defp agent!(harness) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "taught-#{System.unique_integer([:positive])}",
        name: "Taught",
        kind: :chat,
        harness: harness,
        model: "a-model",
        profile: "personal",
        permission: :run_free,
        instructions: "First text.",
        tools: ["status.*"]
      })

    agent
  end

  defp change!(agent, attrs) do
    agent = Agents.get(agent.id)
    {:ok, _} = Agents.update(:owner, agent, attrs, agent.version)
  end

  defp open!(agent) do
    id = start!(agent.id)
    await_event(id, {:session_started, _})
    id
  end

  # One session with one turn, which ends as an idle one does.
  defp talk!(agent, log) do
    id = open!(agent)
    say!(id, "m-#{System.unique_integer([:positive])}", "hello")
    await_status(id, :running)
    await_status(id, :idle)
    close!(id)
    List.last(FakeHarness.prompts(log))["text"]
  end

  defp close!(id) do
    :ok = Runtime.end_session(id, :idle)
    await_status(id, :ended)
  end

  # The fake gets no log to write to on Antigravity, which takes the same path.
  for harness <- [:codex, :grok] do
    @tag spec: "ontic.runtime.session.req.changed_instructions"
    test "a resumed conversation on #{harness} reads the new text once", %{log: log} do
      agent = agent!(unquote(harness))
      refute talk!(agent, log) =~ @heading
      refute talk!(agent, log) =~ @heading
      assert List.last(FakeHarness.starts(log))["resume"]

      change!(agent, %{instructions: "Second text. Call status.project."})
      # A session that ends before its first turn passed nothing on.
      agent |> open!() |> close!()

      text = talk!(agent, log)
      assert text =~ @heading
      assert text =~ "Second text. Call status_project."
      refute talk!(agent, log) =~ @heading

      change!(agent, %{permission: :ask})
      refute talk!(agent, log) =~ @heading
      assert Repo.aggregate(from(x in Session, where: x.agent_id == ^agent.id), :count) == 6
    end
  end

  @tag spec: "ontic.runtime.session.req.changed_instructions"
  test "Claude takes them at the start, so its turn carries none", %{log: log} do
    agent = agent!(:claude)
    talk!(agent, log)
    change!(agent, %{instructions: "Second text."})
    refute talk!(agent, log) =~ @heading
    assert List.last(FakeHarness.starts(log))["resume"]
  end
end
