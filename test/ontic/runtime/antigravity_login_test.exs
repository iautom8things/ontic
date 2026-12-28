defmodule Ontic.Runtime.AntigravityLoginTest do
  # An agent and a conversation from before Antigravity's login changed its name go on after
  # the upgrade, on the same login and in the same conversation.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, Domains, Repo, Runtime, Threads}
  alias Ontic.Agents.ProfileMoves
  alias Ontic.Domains.{Antigravity, ProfileDomain}
  alias Ontic.Sessions.Session

  @spec_id "ontic.domains.antigravity_login"

  # The one row an older release had, and an agent, a thread and a conversation on it.
  setup do
    Ontic.TestEnv.put(Ontic.Instances.Config,
      domains: [:work, :personal],
      enabled_harnesses: [:claude, :antigravity]
    )

    {:ok, _} =
      Ontic.Ledger.transact({:system, :seeds}, "Seeded", fn _ ->
        ProfileDomain
        |> Repo.get_by!(harness: :antigravity, profile: "default")
        |> Ecto.Changeset.change(profile: "personal")
        |> Repo.update()
      end)

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "old-login",
        name: "Old login",
        kind: :chat,
        harness: :antigravity,
        model: "gemini-4-neon",
        profile: "personal",
        permission: :ask
      })

    {:ok, thread} = Threads.create_standalone(%{agent: agent}, by: :owner)
    assert thread.profile == "personal"

    id = start!(agent, thread_id: thread.id)
    await_event(id, {:session_started, _})
    say!(id, "m-1", "first")
    await_status(id, :running)
    await_status(id, :idle)
    :ok = Runtime.end_session(id, :idle)
    await_status(id, :ended)

    %{agent: agent, thread: thread, first: Repo.get!(Session, id)}
  end

  defp profile(agent),
    do: agent.id |> Agents.get() |> Agents.current_version() |> Map.get(:profile)

  defp goes_on!(s) do
    id = start!(Agents.get(s.agent.id), thread_id: s.thread.id)
    say!(id, "m-2", "go on")
    await_status(id, :running)
    await_status(id, :idle)
    next = Repo.get!(Session, id)
    # The fake keeps the conversation's id only when it was asked to resume it.
    assert next.harness_session_id == s.first.harness_session_id
    assert next.parent_session_id == s.first.id
    next
  end

  @tag spec: @spec_id
  test "the agent and thread take the new name, and the conversation goes on under it", s do
    assert {s.first.profile, s.first.domain} == {"personal", :personal}
    Antigravity.upgrade!()
    ProfileMoves.run()
    assert {profile(s.agent), Threads.get(s.thread.id).profile} == {"default", "default"}

    next = goes_on!(s)
    assert next.domain == :personal
    assert Domains.domain_of({:antigravity, next.profile}) == :personal
  end

  # A session that was open when Ontic stopped for the upgrade.
  @tag spec: @spec_id
  test "an open session goes on in its own row under the new name", s do
    Repo.update_all(from(x in Session, where: x.id == ^s.first.id),
      set: [status: :idle, ended_at: nil, end_reason: nil]
    )

    Antigravity.upgrade!()
    ProfileMoves.run()

    id = start!(Agents.get(s.agent.id), thread_id: s.thread.id)
    assert id == s.first.id
    say!(id, "m-2", "go on")
    await_status(id, :running)
    await_status(id, :idle)
    open = Repo.get!(Session, id)
    assert {open.profile, open.domain} == {"default", :personal}
    assert open.harness_session_id == s.first.harness_session_id
  end
end
