defmodule Ontic.Domains.WatchDispatchTest do
  # async: false -- migrates a scratch database for independent committing connections
  use Ontic.DataCase, async: false

  @moduletag :domains
  alias Ontic.{Agents, Domains, LockWait, ToolsHelpers}
  alias Ontic.Runtime.Inbox

  @profile {:codex, "team"}

  setup do
    repo = LockWait.start!()

    session =
      ToolsHelpers.session!(Agents.get("triage-pm"), harness: :codex, profile: "team", turn: 0)

    %{repo: repo, session: session}
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "Personal dispatch and revocation wait for one another in profile-first order", %{
    repo: repo,
    session: session
  } do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Runtime.topic(session.id))
    first = enqueue!(session, "first")

    # Pause dispatch on the inbox row. Revocation must already be blocked
    # by dispatch's profile lock, not by this connection's inbox lock.
    {:ok, {dispatch, revoke}} =
      Repo.transaction(fn ->
        Repo.one!(from r in Inbox.Row, where: r.id == ^first.id, lock: "FOR UPDATE")

        {dispatch, reader} =
          LockWait.waiting(repo, LockWait.backend(), fn ->
            Inbox.claim_watch!(session, first.id)
          end)

        # This lock conflicts with FOR SHARE, but not a foreign key's KEY SHARE.
        assert LockWait.held?(
                 Repo.all(
                   from m in Ontic.Domains.ProfileDomain,
                     where: m.harness == ^session.harness and m.profile == ^session.profile,
                     lock: "FOR NO KEY UPDATE SKIP LOCKED"
                 )
               )

        {revoke, _writer} =
          LockWait.waiting(repo, reader, fn ->
            Domains.set_profile_domain(:owner, @profile, :work)
          end)

        {dispatch, revoke}
      end)

    assert Task.await(dispatch)
    assert {:ok, _} = Task.await(revoke)
    assert_receive {:session, _, {:inbox_delivered, %{message_id: "first"}}}
    assert %{text: nil, attachments: %{"watch_domain" => "personal"}} = Repo.reload!(first)

    {:ok, _} = Domains.set_profile_domain(:owner, @profile, :personal)
    second = enqueue!(session, "second")

    {:ok, dispatch} =
      Repo.transaction(fn ->
        {:ok, _} = Domains.set_profile_domain(:owner, @profile, :work)

        {dispatch, _reader} =
          LockWait.waiting(repo, LockWait.backend(), fn ->
            Inbox.claim_watch!(session, second.id)
          end)

        dispatch
      end)

    refute Task.await(dispatch)
    assert %{text: nil, attachments: %{"skipped" => "domain_revoked"}} = Repo.reload!(second)
    refute_received {:session, _, {:inbox_delivered, %{message_id: "second"}}}
  end

  defp enqueue!(session, message_id) do
    from = %{session_id: session.id, via: "pr.watch", watch_domain: :personal}

    {:ok, row} =
      Inbox.put(session.id, %{by: :peer, from: from, message_id: message_id, text: "Private CI"})

    row
  end
end
