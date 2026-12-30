defmodule Ontic.Runtime.NoticesTest do
  use ExUnit.Case, async: true

  @moduletag :runtime
  @moduletag spec: "ontic.runtime.session.req.notices_together"

  alias Ontic.Runtime.Notices

  setup do: Ontic.TestEnv.mark_async()

  defp notice(id, via, body, more \\ %{}) do
    Map.merge(
      %{
        id: "row-" <> id,
        message_id: id,
        by: :peer,
        via: via,
        text: "[Ontic: Someone, sent this with #{via}. Not from Owner.]\n\n" <> body
      },
      more
    )
  end

  defp worker(id, body \\ "Worker notice: done."), do: notice(id, "workers.notify", body)

  defp pr(id, number, events),
    do:
      notice(id, "pr.watch", "PR watch: northwind/app##{number} (state: open). #{id}.", %{
        pr_events: events
      })

  defp ids(msgs), do: Enum.map(msgs, & &1.message_id)

  test "takes the notices in front and stops at any other message" do
    owner = %{id: "o", message_id: "o", by: :owner, text: "hi"}
    schedule = notice("s", "schedules", "Look around.")

    for other <- [owner, schedule, notice("a", "messages.send", "A question?")] do
      queue = [worker("w1"), pr("p1", 1, ["checks_passed"]), other, worker("w2")]
      assert {taken, rest} = Notices.take(queue)
      assert ids(taken) == ["w1", "p1"]
      assert ids(rest) == [other.message_id, "w2"]
      assert {[], [^other | _]} = Notices.take([other | queue])
    end
  end

  test "one turn has a limit in number and in size, and one long notice still goes" do
    assert {taken, rest} = Notices.take(for n <- 1..25, do: worker("w#{n}"))
    assert {length(taken), length(rest)} == {20, 5}

    long = String.duplicate("x", 9_000)
    assert {[_], [_, _]} = Notices.take([worker("a", long), worker("b", long), worker("c")])
    assert {[_], [_]} = Notices.take([worker("a", long <> long), worker("b")])
  end

  test "the text comes apart into the notices it was made of" do
    msgs = [pr("p1", 1, ["checks_passed"]), worker("w1", "First line.\n\nSecond part.")]
    joined = Notices.join(msgs)

    assert joined.message_id == "p1"
    assert joined.via == "workers.notify"
    assert joined.together == msgs
    assert joined.text =~ ~r/\A\[Ontic: 2 notices in one turn\. Not from .+\.\]\n\n\[Ontic: /
    assert Notices.read(joined.text) == Enum.map(msgs, & &1.text)
    assert {:agent, words} = Ontic.Threads.Said.read(joined.text)
    assert words =~ "First line.\n\nSecond part."
    refute words =~ "[Ontic:"
    assert Notices.read(hd(msgs).text) == nil
    assert Notices.read("What about these 2 notices in one turn?") == nil
  end

  test "an older notice about a pull request goes short once all it says is out of date" do
    msgs = [
      pr("failed", 1, ["checks_failed"]),
      pr("other", 2, ["checks_failed"]),
      pr("conflict", 1, ["merge_conflict", "checks_failed"]),
      pr("changes", 1, ["changes_requested"]),
      pr("passed", 1, ["checks_passed"]),
      # Queued by an older release, so nobody knows what it is about.
      notice("unknown", "pr.watch", "PR watch: northwind/app#1. unknown.")
    ]

    shown = Notices.shorten(msgs)
    assert ids(shown) == ids(msgs)
    assert for({old, new} <- Enum.zip(msgs, shown), old != new, do: old.message_id) == ["failed"]
    assert hd(shown).text =~ "northwind/app#1. Out of date."

    assert [failed, conflict, merged] =
             Notices.shorten([hd(msgs), Enum.at(msgs, 2), pr("merged", 1, ["merged"])])

    assert failed.text =~ "Out of date" and conflict.text =~ "Out of date"
    assert merged.text =~ "merged."
  end
end
