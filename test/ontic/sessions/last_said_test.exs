defmodule Ontic.Sessions.LastSaidTest do
  use ExUnit.Case, async: true

  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.{LastSaid, Session}

  @moduletag :runtime
  @moduletag spec: "ontic.web.shell.req.last_said"

  test "line/1 is the first line with words, without Markdown" do
    assert LastSaid.line("\n---\n## Done\n\nAll of it.") == "Done"

    assert LastSaid.line("- **Merged** [PR 7](https://example.com/7) with `gh`") ==
             "Merged PR 7 with gh"

    assert LastSaid.line("```sh\nmix test\n```\nThe tests pass.") == "The tests pass."
    assert LastSaid.line("Zuri owns it [[f-7k2q9mx]], since May.") == "Zuri owns it, since May."
    assert LastSaid.line("```\nstill open") == nil
    assert LastSaid.line(" \n***") == nil
    assert String.length(LastSaid.line(String.duplicate("é", 400))) == 160
  end

  test "a chat's or worker's line is kept, a helper's is not, and an empty message keeps the last one" do
    chat = %Session{id: Ecto.UUID.generate(), kind: :chat}
    helper = %Session{id: Ecto.UUID.generate(), kind: :helper}

    assert LastSaid.get(chat) == nil
    for session <- [chat, helper], do: LastSaid.heard(session, "I start with the index.")
    LastSaid.heard(chat, "\n")

    assert LastSaid.get(chat) == "I start with the index."
    assert LastSaid.get(helper) == nil
  end

  test "a transcript that cannot be read leaves no line and the reader alive" do
    session = %Session{
      id: Ecto.UUID.generate(),
      kind: :chat,
      harness: :claude,
      pointer: %{"home" => 1}
    }

    table = :ets.whereis(LastSaid)
    state = %{read?: true, timer: nil}

    assert {:noreply, ^state} = LastSaid.handle_cast({:read, session}, state)
    assert :ets.lookup(table, session.id) == [{session.id, nil}]
  end

  test "many messages arm one read of the rows" do
    assert {:noreply, %{timer: timer} = state} =
             LastSaid.handle_cast(:tell, %{read?: false, timer: nil})

    assert {:noreply, ^state} = LastSaid.handle_cast(:tell, state)
    Process.cancel_timer(timer)
  end

  test "said/2 joins the chunks of one message in order" do
    ring =
      for {id, text} <- [{"b", "Other"}, {"a", "two"}, {"a", "one "}],
          do: %{event: {:text_delta, %{message_id: id, text: text}}}

    assert Core.said(struct(Core, ring: ring), "a") == "one two"
  end
end
