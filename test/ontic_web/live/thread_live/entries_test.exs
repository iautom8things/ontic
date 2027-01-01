defmodule OnticWeb.ThreadLive.EntriesTest do
  # Entries as data: one run per finished turn, its evidence row's counts,
  # the work row's words while the turn runs, and the same rows from
  # storage as from the live stream (Layout C, part 2).
  use ExUnit.Case, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.{Entries, RemoteActivity}

  @at ~U[2026-12-07 09:00:00Z]

  @reply """
  The Support triage source points at a folder with no board, so the backfill failed.

  ## Evidence

  - `lib/ontic/sources.ex:66` - Runs bw list in the source path
  - `01a24b4e-6049-7bf0-a784-b7d1f3243a76` - The backfill run that failed
  """

  defp at(n), do: DateTime.add(@at, n, :second)
  defp stamp(seq, event), do: %{seq: seq, at: at(seq), event: event}

  @tag spec: "ontic.web.threads.req.image_attachments"
  test "a stored Grok show_image call replays its image and caption" do
    image = %{
      id: "work-00000000-0000-0000-0000-000000000000-" <> String.duplicate("a", 64) <> ".png",
      name: "Test image",
      mime: "image/png",
      width: 1,
      height: 1
    }

    call = %{
      call_id: "grok:1",
      name: "ontic__thread_show_image",
      input: %{},
      output: Jason.encode!(%{image: image, caption: "A small image"})
    }

    message = %{message_id: "grok:0", role: :assistant, text: "", at: @at, tools: [call]}
    image_id = image.id

    assert %{images: [%{id: ^image_id}], caption: "A small image"} =
             Enum.find(Entries.stored([message]), &(&1.type == :images))
  end

  describe "each picture once a turn" do
    defp picture(letter) do
      %{
        id:
          "work-00000000-0000-0000-0000-000000000000-" <> String.duplicate(letter, 64) <> ".png",
        name: "Image from agent",
        mime: "image/png",
        width: 1,
        height: 1
      }
    end

    # A Read of a PNG that came back as an image block, then
    # thread.show_image of the same file with a caption.
    defp read_then_show(image) do
      read = %{
        call_id: "read-1",
        name: "Read",
        input: %{"file_path" => "/tmp/chart.png"},
        output: "",
        images: [image]
      }

      show = %{
        call_id: "show-1",
        name: "mcp__ontic__thread_show_image",
        input: %{"path" => "/tmp/chart.png"},
        output: Jason.encode!(%{image: image, caption: "The chart"})
      }

      [%{message_id: "m-1", role: :assistant, text: "", at: @at, tools: [read, show]}]
    end

    defp images(entries), do: Enum.filter(entries, &(&1.type == :images))

    @tag spec: "ontic.web.threads.req.image_once"
    test "a page that reattaches mid-turn upgrades a stored Read's picture once, in place" do
      image = picture("a")
      image_id = image.id
      prompt = %{message_id: "u-1", role: :user, text: "Draw it", at: @at, tools: []}
      [read] = read_then_show(image)
      read = %{read | tools: Enum.take(read.tools, 1)}
      reply = %{message_id: "m-2", role: :assistant, text: "Here", at: at(2), tools: []}
      shown = Jason.encode!(%{image: image, caption: "The chart"})

      ring = [
        stamp(3, {:text_delta, %{message_id: "m-2", text: "Here"}}),
        stamp(4, {:tool_started, %{call_id: "show-1", name: "mcp__ontic__thread_show_image"}}),
        stamp(
          5,
          {:tool_updated,
           %{
             call_id: "show-1",
             status: :completed,
             output: shown,
             result:
               Map.merge(
                 %{status: :completed},
                 Ontic.Attachments.shown_image("thread.show_image", shown)
               )
           }}
        )
      ]

      {entries, _state} = Entries.reattach([prompt, read, reply], ring, 1)

      assert [%{id: "images-read-1", images: [%{id: ^image_id}], caption: "The chart"}] =
               images(entries)

      assert Enum.uniq_by(entries, & &1.id) == entries
    end

    @tag spec: "ontic.web.threads.req.image_once"
    test "thread.show_part's image blocks never show as pictures" do
      call = %{
        call_id: "part-1",
        name: "mcp__ontic__thread_show_part",
        input: %{},
        output: "{}",
        images: [picture("c")]
      }

      message = %{message_id: "m-1", role: :assistant, text: "", at: @at, tools: [call]}
      assert [] = images(Entries.stored([message]))
      refute Ontic.Attachments.inline_images?("mcp__ontic__thread_show_part")
      assert Ontic.Attachments.inline_images?("Read")
    end
  end

  defp say(seq, id, text),
    do: [
      stamp(seq, {:text_delta, %{message_id: id, text: text}}),
      stamp(seq + 1, {:message_done, %{message_id: id}})
    ]

  defp run(seq, id, name, input, output),
    do: [
      stamp(seq, {:tool_started, %{call_id: id, name: name, input: input}}),
      stamp(seq + 1, {:tool_updated, %{call_id: id, status: :completed, output: output}})
    ]

  # A turn that talks, works, talks and works, then replies with Evidence.
  defp turn do
    [stamp(1, {:turn_started, %{turn: 1, by: :owner}})] ++
      say(2, "m-1", "Looking at the triage source first.") ++
      run(4, "c-1", "Bash", %{"command" => "bw list --json --all"}, "no .bw directory found") ++
      say(6, "m-2", "bw found no board there. Reading how the source runs it.") ++
      run(
        8,
        "c-2",
        "Read",
        %{"file_path" => "/r/lib/ontic/sources.ex"},
        "defmodule Ontic.Sources"
      ) ++
      say(10, "m-3", @reply) ++ [stamp(12, {:turn_done, %{stop: "end_turn"}})]
  end

  defp stored do
    tool = fn id, name, input, output, n ->
      %{
        call_id: id,
        name: name,
        input: input,
        output: output,
        started_at: at(n),
        ended_at: at(n + 1)
      }
    end

    [
      %{message_id: "u-1", role: :user, text: "Why did the backfill fail?", tools: [], at: at(0)},
      %{
        message_id: "m-1",
        role: :assistant,
        text: "Looking at the triage source first.",
        at: at(2),
        tools: [
          tool.(
            "c-1",
            "Bash",
            %{"command" => "bw list --json --all"},
            "no .bw directory found",
            4
          )
        ]
      },
      %{
        message_id: "m-2",
        role: :assistant,
        text: "bw found no board there. Reading how the source runs it.",
        at: at(6),
        tools: [
          tool.(
            "c-2",
            "Read",
            %{"file_path" => "/r/lib/ontic/sources.ex"},
            "defmodule Ontic.Sources",
            8
          )
        ]
      },
      %{message_id: "m-3", role: :assistant, text: @reply, at: at(10), tools: []}
    ]
  end

  # Folds events through step/2: the state and every entry, in the order
  # the page shows them, each at its latest.
  defp fold(events, state \\ Entries.new()) do
    Enum.reduce(events, {state, []}, fn stamped, {state, acc} ->
      {state, changed} = Entries.step(state, stamped)

      {state,
       Enum.reduce(changed, acc, fn entry, acc ->
         case Enum.find_index(acc, &(&1.id == entry.id)) do
           nil -> acc ++ [entry]
           i -> List.replace_at(acc, i, entry)
         end
       end)}
    end)
  end

  defp runs(entries), do: Enum.filter(entries, &(&1.type == :run))

  defp rows(entries) do
    for entry <- entries, entry.type != :you do
      case entry do
        %{type: :run} = run ->
          {run.id, Enum.map(run.calls, &{&1.call_id, &1.status}), Entries.tally(run),
           run.evidence, run.reply && run.reply.id}

        %{type: :agent} = msg ->
          {msg.id, msg.text, msg.head?, msg[:reply_run]}
      end
    end
  end

  @tag spec: [
         "ontic.web.threads.req.one_line_tool_rows",
         "ontic.web.threads.scenario.one_run_per_turn"
       ]
  test "a turn that talks, works, talks and works yields one run once done, under its last message" do
    {open, shown} = turn() |> Enum.drop(-1) |> fold()

    assert runs(shown) == []
    assert %{calls: [%{call_id: "c-1"}, %{call_id: "c-2"}]} = Entries.open_run(open)

    {_state, entries} = fold(turn())

    assert Enum.map(entries, & &1.id) == ~w(msg-m-1 msg-m-2 msg-m-3 run-c-1)
    assert [run] = runs(entries)
    assert run.done? and not run.head?

    assert Enum.map(run.calls, &{&1.call_id, &1.status}) == [
             {"c-1", :completed},
             {"c-2", :completed}
           ]

    assert run.reply == %{id: "msg-m-3"}
  end

  @tag spec: [
         "ontic.web.threads.req.evidence_fold",
         "ontic.web.threads.scenario.one_run_per_turn"
       ]
  test "a finished turn yields one evidence row with the right counts" do
    {_state, entries} = fold(turn())
    [run] = runs(entries)

    assert Entries.tally(run) == %{refs: 2, commands: 2, facts: 0}
    assert ThreadComponents.evidence_label(Entries.tally(run)) == "Evidence · 2 refs · 2 commands"

    assert [
             %{ref: "lib/ontic/sources.ex:66", what: "Runs bw list in the source path"},
             %{ref: "01a24b4e-6049-7bf0-a784-b7d1f3243a76", what: "The backfill run that failed"}
           ] = run.evidence

    assert ThreadComponents.evidence_label(%{refs: 1, commands: 0, facts: 2}) ==
             "Evidence · 1 ref · 2 facts"

    doc = render_entries(entries)
    row = LazyHTML.query(doc, "a#run-c-1-evidence[href='/chat/diagnose?evidence=run-c-1']")
    assert LazyHTML.text(row) =~ "Evidence · 2 refs · 2 commands"
    assert LazyHTML.attribute(row, "aria-expanded") == ["false"]

    assert LazyHTML.query(doc, "[aria-label='Copy reply']") |> LazyHTML.attribute("id") ==
             ["msg-m-3-copy"]

    assert LazyHTML.query(doc, "#msg-m-3-head > .o-copy-row #msg-m-3-copy[data-run=run-c-1]")
           |> Enum.count() == 1

    # The reply's Evidence section leaves its prose for the row.
    prose =
      render_component(&ThreadComponents.message_text/1,
        id: "msg-m-3",
        text: @reply,
        evidence: :row
      )

    refute prose =~ "Evidence"
    refute prose =~ "sources.ex"
    assert prose =~ "so the backfill failed"
  end

  @tag spec: [
         "ontic.web.threads.req.reattach_once",
         "ontic.web.threads.req.one_line_tool_rows",
         "ontic.web.threads.scenario.one_run_per_turn"
       ]
  test "a stored thread and a live one yield the same rows" do
    {_state, live} = fold(turn())
    {stored, _state} = Entries.reattach(stored(), [], nil)

    assert rows(stored) == rows(live)
    assert Entries.stored(stored()) |> runs() |> Enum.map(& &1.id) == ["run-c-1"]

    # A page that reattaches mid-turn shows no run until the turn ends; the
    # ring's turn_done updates the reply with its actions and adds the run.
    {mid, state} =
      Entries.reattach(Enum.take(stored(), 1), Enum.drop(turn(), 1) |> Enum.drop(-1), 1)

    assert runs(mid) == []

    {_state, [%{type: :agent}, %{type: :run}] = finished} =
      Entries.step(state, List.last(turn()))

    assert rows(finished) == rows(Enum.take(live, -2))
  end

  @tag spec: "ontic.web.threads.req.turn_outcome"
  test "a finished turn names its files, its last tests and its open questions, and nothing it cannot prove" do
    edit = fn path ->
      {"Edit", %{"file_path" => path, "old_string" => "a", "new_string" => "b"}}
    end

    shell = fn command -> {"Bash", %{"command" => command}} end

    line = fn calls, status ->
      tools =
        for {{{name, input}, output}, n} <- Enum.with_index(calls),
            do: %{call_id: "t-#{n}", name: name, input: input, output: output}

      message = %{message_id: "m-1", role: :assistant, text: "Done.", at: @at, tools: tools}
      hold = %Ontic.Holds.Hold{id: "h", ref: "h-7", n: 7, kind: :decision_ask, status: status}
      [run] = [message] |> Entries.stored() |> runs()
      entry = Entries.attach_holds(run, [%{hold | payload: %{}, inserted_at: @at}])
      doc = [entry] |> render_entries() |> LazyHTML.query("[data-entry=run]")
      doc |> LazyHTML.text() |> String.split() |> Enum.join(" ")
    end

    asked = {{"mcp__ontic__decisions_ask", %{"topic" => "Rounding"}}, ~s({"hold":"h-7"})}
    red = {shell.("mix test | tail -1"), "24 tests, 3 failures"}
    green = {shell.("mix test"), "24 tests, 0 failures"}
    a = {edit.("/app/lib/a.ex"), "ok"}
    b = {edit.("/app/lib/b.ex"), "ok"}

    done = line.([a, red, b, a, green, asked], :pending)
    assert done =~ "Last tests passed 1 open question Edited 2 files a.ex, b.ex"

    refute line.([a, asked], :approved) =~ "question"
    assert line.([a, red], :approved) =~ "Last tests failed"
    assert line.([green, a], :approved) =~ "Last tests passed, files edited since"
    assert line.([{shell.("mix test > out"), ""}], :approved) =~ "Tests ran, result not seen"

    quiet = line.([{shell.("git status"), "24 tests, 0 failures"}], :approved)
    refute quiet =~ "tests"
    refute quiet =~ "Edited"
  end

  @tag spec: "ontic.web.threads.req.activity_copy"
  test "a held, denied or withdrawn call says that it has not run, and a held draft was written" do
    line = fn name, input, output, hold ->
      tool = %{call_id: "t-0", name: name, input: input, output: output}
      message = %{message_id: "m-1", role: :assistant, text: "Done.", at: @at, tools: [tool]}
      [run] = [message] |> Entries.stored() |> runs()

      hold =
        struct(%Ontic.Holds.Hold{id: "h", ref: "h-7", n: 7, payload: %{}, inserted_at: @at}, hold)

      %{calls: [call]} = Entries.attach_holds(run, [hold])

      # A linked machine sends the same call as JSON.
      json = %{id: "r1", type: :run, at: nil, calls: [call]} |> RemoteActivity.run_json()

      %{calls: [linked]} =
        json |> Jason.encode!() |> Jason.decode!() |> RemoteActivity.run("studio")

      words = Ontic.Activity.words(call)
      assert Ontic.Activity.words(linked) == words

      (&ThreadComponents.call_line/1)
      |> render_component(call: linked)
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.split()
      |> Enum.join(" ")
    end

    post = fn status ->
      line.("mcp__annex__slack_post_message", %{}, "Held as hold h-7.", %{
        kind: :tool,
        status: status,
        payload: %{"tool_use_id" => "t-0"}
      })
    end

    assert post.(:pending) =~ "Wants to send"
    assert post.(:pending) =~ ~r/Held$/
    assert post.(:denied) =~ "Did not send"
    assert post.(:withdrawn) =~ "Did not send"
    assert post.(:approved) =~ "Sent"

    draft =
      &line.("mcp__ontic__outbox_draft", %{"to" => "Ada"}, ~s({"hold":"h-7"}), %{
        kind: :draft,
        status: &1
      })

    assert draft.(:pending) =~ "Drafted"
    assert draft.(:denied) =~ "Drafted"
  end

  defp render_entries(entries) do
    entries
    |> Enum.map_join(fn entry ->
      render_component(&ThreadComponents.entry/1,
        entry: entry,
        evidence: &"/chat/diagnose?evidence=#{&1}"
      )
    end)
    |> LazyHTML.from_fragment()
  end

  @tag spec: "ontic.web.threads.req.one_line_tool_rows"
  test "the work row reads what the agent does now: a running call, Writing, Waiting on you, else Thinking" do
    {state, _} = fold([stamp(1, {:turn_started, %{turn: 1}})])
    assert Entries.live(state).text == "Thinking"

    # Plumbing never shows, and whitespace is no writing.
    {quiet, _} =
      fold(
        [
          stamp(
            2,
            {:tool_started,
             %{call_id: "c-0", name: "ToolSearch", input: %{"query" => "select:Read"}}}
          ),
          stamp(3, {:text_delta, %{message_id: "m-0", text: "\n  "}})
        ],
        state
      )

    assert Entries.live(quiet) == %{text: "Thinking", call: nil, waiting?: false}

    {state, _} =
      fold(
        [
          stamp(
            2,
            {:tool_started,
             %{
               call_id: "c-1",
               name: "Bash",
               input: %{"command" => "mix test", "description" => "Run the backoff tests"}
             }}
          )
        ],
        state
      )

    assert %{text: "Running the backoff tests", call: %{call_id: "c-1"}} = Entries.live(state)

    {state, _} =
      fold(
        [stamp(3, {:tool_updated, %{call_id: "c-1", status: :completed, output: "ok"}})],
        state
      )

    assert Entries.live(state).text == "Thinking"

    {writing, _} =
      fold([stamp(4, {:text_delta, %{message_id: "m-1", text: "Tests pass."}})], state)

    assert Entries.live(writing).text == "Writing"

    {done, _} = fold([stamp(5, {:message_done, %{message_id: "m-1"}})], writing)
    assert Entries.live(done).text == "Thinking"

    {waiting, _} =
      fold(
        [
          stamp(
            6,
            {:tool_started, %{call_id: "c-2", name: "Bash", input: %{"command" => "git push"}}}
          ),
          stamp(7, {:approval_requested, %{request_id: "r-1", call_id: "c-2", tool: "Bash"}})
        ],
        done
      )

    assert %{text: "Waiting on you", waiting?: true} = Entries.live(waiting)
  end

  # What the calling process spends, counted in reductions, not wall time:
  # the regex engine charges every step it backtracks to its caller.
  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, now} = Process.info(self(), :reductions)
    now - before
  end

  @tag spec: [
         "ontic.web.threads.req.linear_scanners",
         "ontic.web.threads.scenario.long_text_scans_linear"
       ]
  test "a turn's Evidence reads a long run of backticks or tildes in one pass" do
    read = &Entries.evidence([&1])

    for {name, build} <- [
          backticks: &String.duplicate("`", &1),
          tildes: &String.duplicate("~", &1),
          inline: &("See `lib/a.ex` " <> String.duplicate("`", &1) <> "y")
        ] do
      growth =
        reductions(fn -> read.(build.(100_000)) end) / reductions(fn -> read.(build.(10_000)) end)

      assert growth < 20, "#{name} grows faster than its text"
    end
  end

  ## Shown files

  @shown_output Jason.encode!(%{
                  shown: "Shown to Owner: 2 files, 60 lines. Do not repeat their text.",
                  files: [
                    %{path: "/r/lib/ontic/tools.ex", name: "lib/ontic/tools.ex", lines: "1-20"},
                    %{path: "/r/lib/ontic/turns.ex", name: "lib/ontic/turns.ex", lines: "1-40"}
                  ],
                  errors: ["lib/gone.ex: no such file."]
                })

  @shown_input %{
    "files" => [
      %{"path" => "lib/ontic/tools.ex", "lines" => "1-20"},
      %{"path" => "lib/ontic/turns.ex", "lines" => "1-40"},
      %{"path" => "lib/gone.ex"}
    ],
    "caption" => "The registry and the turn check."
  }

  defp shown_turn(say?) do
    [stamp(1, {:turn_started, %{turn: 1, by: :owner}})] ++
      if(say?, do: say(2, "m-1", "Here are the two files."), else: []) ++
      run(4, "c-show", "mcp__ontic__thread.show_file", @shown_input, @shown_output) ++
      say(6, "m-2", "Both are short.") ++ [stamp(8, {:turn_done, %{stop: "end_turn"}})]
  end

  defp shown_stored(say?) do
    [
      %{message_id: "u-1", role: :user, text: "Show me the registry", tools: [], at: at(0)},
      %{
        message_id: "m-1",
        role: :assistant,
        text: if(say?, do: "Here are the two files.", else: ""),
        at: at(2),
        tools: [
          %{
            call_id: "c-show",
            name: "mcp__ontic__thread.show_file",
            input: @shown_input,
            output: @shown_output,
            started_at: at(4),
            ended_at: at(5)
          }
        ]
      },
      %{message_id: "m-2", role: :assistant, text: "Both are short.", tools: [], at: at(6)}
    ]
  end

  @tag spec: "ontic.terminals.page_opened"
  test "a terminal the agent opened stands where its call ran, live and from storage" do
    output = ~s({"terminal": {"id": "t-1", "title": "tide server", "you_may": "type"}})
    input = %{"title" => "tide server"}

    turn =
      [stamp(1, {:turn_started, %{turn: 1, by: :owner}})] ++
        say(2, "m-1", "I start the server.") ++
        run(4, "c-open", "mcp__ontic__terminal.open", input, output) ++
        [stamp(8, {:turn_done, %{stop: "end_turn"}})]

    {_state, live} = fold(turn)
    assert Enum.map(live, & &1.id) == ~w(msg-m-1 terminal-c-open run-c-open)

    assert %{type: :terminal, terminal: %{id: "t-1", title: "tide server"}} =
             Enum.find(live, &(&1.id == "terminal-c-open"))
  end

  @tag spec: "ontic.web.threads.req.shown_files"
  test "a shown file stands where its call ran, at once, live and from storage, and the run still counts the call" do
    {open, live_so_far} = shown_turn(true) |> Enum.take(5) |> fold()

    # The call finished: its files are on the page before the turn ends.
    assert Enum.map(live_so_far, & &1.id) == ~w(msg-m-1 files-c-show)
    assert Entries.live(open).text in ["Thinking", "Writing"]

    {_state, live} = fold(shown_turn(true))
    assert Enum.map(live, & &1.id) == ~w(msg-m-1 files-c-show msg-m-2 run-c-show)

    files = Enum.find(live, &(&1.type == :files))
    refute files.head?
    assert files.caption == "The registry and the turn check."

    assert Enum.map(files.files, &{&1.name, &1.from, &1.to}) ==
             [{"lib/ontic/tools.ex", 1, 20}, {"lib/ontic/turns.ex", 1, 40}]

    assert files.missed == ["lib/gone.ex: no such file."]
    assert [%{calls: [%{call_id: "c-show", status: :completed, hint: "60 lines"}]}] = runs(live)

    {stored, _state} = Entries.reattach(shown_stored(true), [], nil)
    assert Enum.map(stored, & &1.id) == ~w(you-s-u-1 msg-m-1 files-c-show msg-m-2 run-c-show)
    assert Enum.find(stored, &(&1.type == :files)) |> Map.delete(:at) == Map.delete(files, :at)

    # The session reader draws them in the same place.
    assert Entries.stored(shown_stored(true)) |> Enum.map(& &1.id) ==
             ~w(you-s-u-1 msg-m-1 files-c-show msg-m-2 run-c-show)
  end

  describe "subagents" do
    # A turn that starts a background subagent with Claude's Agent call,
    # whose call returns at once, and ends while the subagent still runs.
    defp subagent_turn do
      [
        stamp(1, {:turn_started, %{turn: 1, by: :owner}}),
        stamp(
          2,
          {:tool_started,
           %{
             call_id: "c-a",
             name: "Agent",
             input: %{"description" => "Read the sources", "subagent_type" => "Explore"}
           }}
        ),
        stamp(
          3,
          {:work_started,
           %{
             work_id: "w1",
             name: "Read the sources",
             agent_type: "Explore",
             call_id: "c-a",
             background?: true
           }}
        ),
        stamp(4, {:tool_updated, %{call_id: "c-a", status: :completed, output: "launched"}}),
        stamp(
          5,
          {:work_updated, %{work_id: "w1", tokens: 17_187, tool_uses: 1, last_action: "Bash"}}
        )
      ] ++
        run(6, "c-1", "Bash", %{"command" => "mix test"}, "ok") ++
        say(8, "m-1", "The explorer is reading the sources.") ++
        [stamp(10, {:turn_done, %{stop: :end_turn}})]
    end

    @tag spec: ["ontic.web.threads.req.subagent_strip", "ontic.web.threads.req.subagent_evidence"]
    test "a subagent shows in the strip, not the entries, stays after its turn, and settles in that turn's run" do
      events = subagent_turn()
      {state, entries} = fold(events)

      # Its start and progress added no entry: the turn's message and run only.
      assert Enum.map(entries, & &1.type) == [:agent, :run]
      [run] = runs(entries)

      assert [%{work_id: "w1", status: :running}] = run.subagents
      assert Entries.tally(run) == %{refs: 0, commands: 1, facts: 0, subagents: 1}

      assert ThreadComponents.evidence_label(Entries.tally(run)) ==
               "Evidence · 1 subagent · 1 command"

      assert [
               %{
                 work_id: "w1",
                 name: "Read the sources",
                 agent_type: "Explore",
                 tokens: 17_187,
                 tool_uses: 1,
                 last_action: "Bash",
                 started_at: started
               }
             ] = Entries.live_work(state)

      assert started == at(3)

      done =
        stamp(
          20,
          {:work_done,
           %{work_id: "w1", status: :completed, summary: "Three sources read.", tool_uses: 4}}
        )

      assert {state, []} = Entries.step(state, done)
      assert Entries.live_work(state) == []

      {[{run_id, item}], state} = Entries.take_settled(state)
      assert run_id == run.id
      assert state.settled == []

      assert %{status: :completed, summary: "Three sources read.", tool_uses: 4, tokens: 17_187} =
               item

      assert item.duration_ms == 17_000

      run = Entries.settle_run(run, item)
      assert [%{work_id: "w1", status: :completed}] = run.subagents
      assert [%{call_id: "c-1"}] = Entries.work_calls(run)
    end

    defp stored_subagents do
      [
        %{message_id: "u-1", role: :user, text: "Explore it", tools: [], at: at(0)},
        %{
          message_id: "m-1",
          role: :assistant,
          text: "Two explorers are on it.",
          at: at(2),
          tools: [
            %{
              call_id: "c-a",
              name: "Agent",
              input: %{"description" => "Read the sources", "subagent_type" => "Explore"},
              output: "Async agent launched successfully.\nagentId: w1 (internal ID)",
              started_at: at(2),
              ended_at: at(3),
              subagent_meta: %{agent_id: "w1"}
            },
            %{
              call_id: "c-b",
              name: "Agent",
              input: %{"description" => "Count the tests"},
              output: "There are 1,204 tests.",
              started_at: at(2),
              ended_at: at(9),
              subagent_meta: %{
                agent_id: "w2",
                status: :completed,
                tokens: 9_000,
                tool_uses: 2,
                duration_ms: 7_000
              }
            },
            %{
              call_id: "c-c",
              name: "spawn_agent",
              input: %{"name" => "pwd_worker"},
              output: "",
              started_at: at(2),
              ended_at: at(2),
              subagent_meta: %{agent_id: "thr-3", name: "pwd_worker"}
            },
            %{
              call_id: "c-d",
              name: "Task",
              input: %{"description" => "Old task"},
              output: "Done.\nagentId: w4",
              started_at: at(2),
              ended_at: at(4)
            }
          ]
        }
      ]
    end

    @tag spec: ["ontic.web.threads.req.subagent_strip", "ontic.web.threads.req.subagent_evidence"]
    test "a reattach takes the session's subagents: a live one runs in the strip and settles in its stored run" do
      snapshot = %{
        live: [
          %{
            work_id: "w1",
            kind: :subagent,
            name: "Read the sources",
            agent_type: "Explore",
            call_id: "c-a",
            background?: true,
            turn: 1,
            started_at: at(3),
            tokens: 4_000,
            tool_uses: 2,
            last_action: "Read"
          }
        ],
        finished: [
          %{
            work_id: "thr-3",
            kind: :subagent,
            name: "pwd_worker",
            call_id: "c-c",
            status: :failed,
            summary: "No such directory",
            duration_ms: 1_200,
            started_at: at(2),
            ended_at: at(4)
          }
        ]
      }

      {entries, state} = Entries.reattach(stored_subagents(), [], nil, [], 0, snapshot)
      [run] = runs(entries)

      assert [
               %{work_id: "w1", status: :running, tokens: 4_000},
               %{work_id: "w2", status: :completed},
               %{work_id: "thr-3", status: :failed, summary: "No such directory"},
               %{work_id: "w4"}
             ] = run.subagents

      assert [%{work_id: "w1", tool_uses: 2, last_action: "Read"}] = Entries.live_work(state)

      {state, []} =
        Entries.step(state, stamp(1, {:work_done, %{work_id: "w1", status: :completed}}))

      assert Entries.live_work(state) == []

      assert {[{run_id, %{work_id: "w1", status: :completed}}], _state} =
               Entries.take_settled(state)

      assert run_id == run.id

      # The old four-argument reattach still reads the same stored run.
      {entries, state} = Entries.reattach(stored_subagents(), [], nil, [])
      assert [%{subagents: [_, _, _, _]}] = runs(entries)
      assert Entries.live_work(state) == []
    end
  end

  @tag spec: "ontic.web.threads.req.paced_page"
  test "a reattached thought stays folded, escaped and separate from the answer" do
    ring = [
      stamp(1, {:thinking_delta, %{message_id: "a", text: "<b>"}}),
      stamp(2, {:thinking_delta, %{message_id: "a", text: "Preview"}}),
      stamp(3, {:thinking, %{message_id: "a", on: false}}),
      stamp(4, {:thinking_delta, %{message_id: "b", text: "Second item"}})
    ]

    {[entry], state} = Entries.reattach([], ring, 1)
    assert %{type: :thought, live?: true, text: "<b>Preview\n\nSecond item"} = entry
    assert {^state, []} = Entries.step(state, List.last(ring))
    doc = render_component(&ThreadComponents.entry/1, entry: entry) |> LazyHTML.from_fragment()
    assert LazyHTML.query(doc, "button[aria-expanded=false]") |> Enum.count() == 1
    assert LazyHTML.query(doc, ".hidden span") |> LazyHTML.text() == "<b>Preview\n\nSecond item"
    {state, _} = Entries.step(state, stamp(5, {:text_delta, %{message_id: "a", text: "Reply"}}))
    {state, entries} = Entries.finish(state, at(6))

    assert [
             %{type: :thought, live?: false},
             %{type: :agent, text: "Reply"},
             %{type: :run, reply: %{id: "msg-a"}}
           ] = entries

    {state, []} = Entries.step(state, stamp(7, {:turn_started, %{turn: 2}}))

    {_, [next]} =
      Entries.step(state, stamp(8, {:thinking_delta, %{message_id: "b", text: "Fresh"}}))

    assert %{type: :thought, text: "Fresh"} = next
    refute next.id == entry.id
  end
end
