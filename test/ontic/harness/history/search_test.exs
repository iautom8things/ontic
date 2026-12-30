defmodule Ontic.Harness.History.SearchTest do
  # Find in a thread over the reader's own pages, from disk.
  use ExUnit.Case, async: true

  @moduletag :harness

  import Ontic.ClaudeTranscript

  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Harness.History.Search

  @tag spec: "ontic.web.threads.req.thread_find"
  test "matches captions but skips screenshot metadata only for image deliveries" do
    page = ~s|The "Schedules" page at `/schedules` in Ontic (390×844, dark).|
    text = "<ontic-context>hidden</ontic-context>\n\n#{page}\n\nCheck these"
    prompt = %{role: :user, text: text, message_id: "snap"}
    window = fn nil -> %{messages: [prompt, %{prompt | message_id: "paste"}], cursor: nil} end

    deliveries = fn ->
      fn [snap, paste] ->
        [Map.put(snap, :attachments, [%{mime: "image/png"}]), paste]
      end
    end

    assert Search.shown(:user, text) == "Check these"

    assert [%{message: %{message_id: "paste"}}] =
             Search.run(window, "Schedules", deliveries: deliveries).matches

    assert [_, %{snippet: "Check these"}] =
             Search.run(window, "Check", deliveries: deliveries).matches
  end

  @tag spec: "ontic.web.threads.req.thread_find"
  test "finds what a person or an agent wrote, and no text Ontic sent as a prompt" do
    peer =
      "[Ontic: Scout, session 01a2b6f2-929c-7ba3-a0e3-db0435268843, sent this with messages.send. Not from Owner.]"

    watch = "[Ontic: Watch · Pier, sent on watch. Not from Owner.]"

    prompts = [
      %{role: :user, message_id: "owner", text: "Where is the needle?"},
      %{role: :user, message_id: "agent", text: "#{peer}\n\nThe needle is here."},
      %{role: :user, message_id: "watch", text: "#{watch}\n\nLook for the needle."},
      %{role: :user, message_id: "note", text: "[Ontic: recovery]\n\nThe needle was in flight."}
    ]

    window = fn nil -> %{messages: prompts, cursor: nil} end
    found = Search.run(window, "needle").matches

    assert Enum.map(found, & &1.message.message_id) |> Enum.sort() == ["agent", "owner"]
    assert Enum.any?(found, &(&1.snippet == "The needle is here."))
    assert Search.run(window, "messages.send").matches == []
  end

  @tag spec: "ontic.web.threads.req.thread_find"
  test "finds a question from the ask window by its words and by what it is about, not by the rest" do
    subject = %{"about" => "pull request acme/ledger #41"}
    text = OnticWeb.AskSheet.message("Why is it red?", subject, "a1 Red lamp")

    window = fn nil ->
      %{messages: [%{role: :user, message_id: "ask", text: text}], cursor: nil}
    end

    shown = "Why is it red? About pull request acme/ledger #41"

    for query <- ["red", "#41"],
        do: assert([%{snippet: ^shown}] = Search.run(window, query).matches)

    assert Search.run(window, "Red lamp").matches == []
    assert Search.run(window, "listed by Ontic").matches == []
  end

  # Thirty turns, so the reader's ten-prompt pages make three.
  defp transcript do
    turns =
      for n <- 1..30 do
        at = "2026-12-09T07:#{String.pad_leading("#{n}", 2, "0")}:00Z"

        prompt =
          if n == 1,
            do: "<ontic-context>\nneedle in the context\n</ontic-context>\n\nTurn 1 asks",
            else: "Turn #{n} asks"

        reply =
          case n do
            3 -> "The needle sits in poller.ex, next to ~/.ssh/id_rsa."
            20 -> "No needle here, only NEEDLE in caps."
            _ -> "Turn #{n} answers."
          end

        [
          prompt(prompt, at, "u-#{n}"),
          thinks_and_calls("m-#{n}", "a needle in thinking", "t-#{n}", "Read", %{}, at),
          result("t-#{n}", "a needle in tool output", at),
          said("m-#{n}", reply, at)
        ]
      end

    {_id, pointer} = write!(List.flatten(turns), "search")
    pointer
  end

  defp window(pointer) do
    fn cursor ->
      {:ok, page} = History.window(pointer, cursor, nil)
      page
    end
  end

  @tag spec: "ontic.web.threads.req.thread_find"
  test "finds what the thread shows, newest first, with the reader's cursors" do
    window = window(transcript())
    result = Search.run(window, "needle", session_id: "s-1")

    assert result.more? == false
    assert [newest, oldest] = result.matches

    # Turn 20's reply on the newest page, case-insensitive.
    assert %{
             session_id: "s-1",
             prompt_index: 11,
             entry_dom_id: "entry-msg-m-20",
             snippet: "No needle here, only NEEDLE in caps."
           } = newest

    # Turn 3's reply on the oldest page, whose cursor is nil; the secret
    # path reads hidden, and the context, thinking and tool output match
    # nothing.
    assert %{cursor: nil, prompt_index: 28, entry_dom_id: "entry-msg-m-3"} = oldest
    assert oldest.snippet == "The needle sits in poller.ex, next to [hidden]."
    assert is_integer(newest.cursor)

    # Cap, blank query, and window_to back to a match's page.
    assert %{matches: [_one], more?: true} = Search.run(window, "asks", max: 1)
    assert %{matches: [], more?: false} = Search.run(window, "  ")

    # As search matches: each word, whole or the start of one, in any order.
    assert %{matches: [%{entry_dom_id: "entry-msg-m-20"}]} =
             Search.run(window, "caps needl", words: true)

    assert %{matches: []} = Search.run(window, "eedle", words: true)

    page = Search.window_to(window, newest.cursor)
    assert page.cursor == newest.cursor
    assert Enum.any?(page.messages, &(&1.message_id == "m-20"))
    refute Enum.any?(page.messages, &(&1.message_id == "m-3"))

    page = Search.window_to(window, oldest.cursor)
    assert page.cursor == nil
    assert page.prompts == 30
    assert Enum.any?(page.messages, &(&1.message_id == "m-3"))
  end

  @tag spec: "ontic.web.shell.req.palette_preview"
  test "a match tells more of its message and what the owner asked before it" do
    at = &"2026-12-09T07:0#{&1}:00Z"

    peer =
      "[Ontic: Scout, session 01a2b6f2-929c-7ba3-a0e3-db0435268843, sent this with messages.send. Not from Owner.]"

    long = String.duplicate("The keeper walks on. ", 60)

    {id, pointer} =
      write!(
        [
          prompt("Where is the lantern?", at.(1)),
          said("m-1", "Somewhere.", at.(1)),
          prompt("Who holds it now?", at.(2)),
          thinks_and_calls("m-2", "plan", "t-2", "Read", %{}, at.(3)),
          result("t-2", "a user of the tool", at.(3)),
          said("m-2", "It hangs here:\n\n#{long}by ~/.ssh/id_rsa, the lantern. #{long}", at.(3)),
          prompt("What comes later?", at.(4)),
          prompt("#{peer}\n\nWhere is the ladder?", at.(5)),
          said("m-3", "The ladder is in the shed.", at.(6))
        ],
        "preview"
      )

    session = %Ontic.Sessions.Session{id: id, harness: :claude, pointer: pointer}
    match = &hd(Search.run(session, &1, words: true, max: 1, positions: false).matches)

    found = match.("lantern")
    assert %{by: :agent, text: "…" <> text} = Search.passage(found.message, "lantern")
    assert text =~ "by [hidden], the lantern." and String.ends_with?(text, "…")
    assert String.length(text) in 600..1_000
    assert Search.asked(session, found, []) == "Who holds it now?"

    # What may not be read is not passed over for an older one.
    assert Search.asked(session, found, keep: &(&1.text =~ "lantern")) == nil

    # An agent asked this one, and a prompt has nothing before it to show.
    assert Search.asked(session, match.("ladder shed"), []) == nil
    asked = match.("where lantern")
    assert Search.passage(asked.message, "where") == %{by: :person, text: "Where is the lantern?"}
    assert Search.asked(session, asked, []) == nil
  end

  @tag spec: "ontic.web.threads.req.thread_find"
  test "the raw filter lets no hit slip, whatever the letters or the length of a line" do
    at = "2026-12-09T07:00:00Z"
    # Past two chunks of 256 KiB, so letters are cut and a line spans several.
    long = String.duplicate("Überfahrt ", 60_000)

    {_id, pointer} =
      write!(
        [
          prompt("Der BRÜCKENZOLL steigt", at, "u-1"),
          said("m-1", long <> "am Ende die Fähre", at),
          thinks_and_calls("m-2", "plan", "t-2", "Read", %{}, at),
          result("t-2", "Brückenzoll in tool output " <> long, at),
          said("m-3", "ΟΔΟΣ und Straße", at)
        ],
        "letters"
      )

    source = %{harness: :claude, pointer: pointer}

    ids = fn q ->
      for m <- Search.run(source, q, words: true, budget_ms: :infinity).matches,
          do: m.message.message_id
    end

    assert ids.("brückenzoll") == ["u-1"]
    assert ids.("fähre") == ["m-1"]
    assert ids.("οδος") == ["m-3"]
    assert ids.("STRAßE") == ["m-3"]

    assert %{matches: [%{cursor: nil, snippet: "Der BRÜCKENZOLL steigt"}], more?: false} =
             Search.run(source, "steigt brückenzoll",
               words: true,
               positions: false
             )
  end
end
