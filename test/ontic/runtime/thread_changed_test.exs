defmodule Ontic.Runtime.ThreadChangedTest do
  # A live session announces each change of its status on the threads
  # topic once its record holds it, so every page's thread rows move
  # (ontic.web.shell.req.live_rail); an extractor on its own does not.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Repo, Runtime, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session

  # The session's status broadcasts and the threads topic's announcements,
  # in the order they reached the test, once the session process is gone.
  defp heard(id, pid, ref) do
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    collect(id, [])
  end

  defp collect(id, acc) do
    receive do
      {:session, ^id, {:status, status}} -> collect(id, [{:status, status} | acc])
      {:thread_changed, key} -> collect(id, [{:announced, key} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @tag spec: "ontic.web.shell.req.live_rail"
  @tag spec: "ontic.web.shell.scn.session_announces"
  @tag spec: "ontic.web.shell.scn.quiet_start_announces"
  test "a chat announces on start and after each status change on the threads topic, with the record holding it",
       %{seeded: s} do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
    id = start!(s.pm)
    key = {:chat, s.pm.id}
    assert_received {:thread_changed, ^key}
    assert Repo.get!(Session, id).status == :starting

    say!(id, "m-1", "hello")
    {pid, ref} = monitor!(id)
    :ok = Runtime.end_session(id)

    heard = heard(id, pid, ref)
    statuses = for {:status, status} <- heard, do: status
    assert :running in statuses and List.last(statuses) == :ended

    # The Triage PM's thread is announced right after each status its own
    # topic carried, the end last, when the record reads ended.
    for {{:status, _status}, i} <- Enum.with_index(heard),
        do: assert(Enum.at(heard, i + 1) == {:announced, key})

    assert Enum.take(heard, -2) == [{:status, :ended}, {:announced, key}]
    assert Repo.get!(Session, id).status == :ended
  end

  @tag spec: "ontic.web.shell.req.live_rail"
  @tag spec: "ontic.web.shell.scn.row_end_announces"
  test "a row ended with no process announces its thread once it reads ended", %{seeded: s} do
    idle =
      ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-7q2", status: :idle})

    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
    :ok = Records.end_row!(idle, :ended_by_owner, DateTime.utc_now())

    assert_received {:thread_changed, {:worker, "bw-7q2"}}
    assert Repo.get!(Session, idle.id).status == :ended
  end
end
