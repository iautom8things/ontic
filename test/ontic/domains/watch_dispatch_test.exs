defmodule Ontic.Domains.WatchDispatchTest do
  # async: false -- migrates a scratch database for independent committing connections
  use Ontic.DataCase, async: false

  @moduletag :domains
  alias Ontic.{Agents, Domains, ToolsHelpers}
  alias Ontic.Runtime.Inbox

  @profile {:codex, "team"}

  setup do
    db = "#{Repo.config()[:database]}_dispatch_#{System.unique_integer([:positive])}"
    config = Keyword.merge(Repo.config(), database: db, pool: DBConnection.ConnectionPool)
    adapter = Repo.__adapter__()
    :ok = adapter.storage_up(config)
    on_exit(fn -> :ok = adapter.storage_down(config) end)
    repo = start_supervised!({Repo, Keyword.put(config, :name, nil)})
    Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
    Repo.put_dynamic_repo(repo)
    Ontic.Ontology.Seeds.run!()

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
        {dispatch, reader} = run_on(repo, fn -> Inbox.claim_watch!(session, first.id) end)
        blocked_by!(reader, backend())

        # This lock conflicts with FOR SHARE, but not a foreign key's KEY SHARE.
        assert [] =
                 Repo.all(
                   from m in Ontic.Domains.ProfileDomain,
                     where: m.harness == ^session.harness and m.profile == ^session.profile,
                     lock: "FOR NO KEY UPDATE SKIP LOCKED"
                 )

        {revoke, writer} =
          run_on(repo, fn -> Domains.set_profile_domain(:owner, @profile, :work) end)

        blocked_by!(writer, reader)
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
        {dispatch, reader} = run_on(repo, fn -> Inbox.claim_watch!(session, second.id) end)
        blocked_by!(reader, backend())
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

  defp backend do
    [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
    pid
  end

  defp run_on(repo, fun) do
    owner = self()

    task =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)

        Repo.checkout(fn ->
          send(owner, {:backend, backend()})
          fun.()
        end)
      end)

    assert_receive {:backend, pid}
    {task, pid}
  end

  defp blocked_by!(waiter, holder) do
    assert Ontic.RuntimeCase.eventually(fn ->
             Repo.query!("SELECT $1::int = ANY(pg_blocking_pids($2))", [holder, waiter]).rows == [
               [true]
             ]
           end)
  end
end
