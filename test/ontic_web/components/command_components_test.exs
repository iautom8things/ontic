defmodule OnticWeb.Components.CommandComponentsTest do
  # A command routine's runs in words, its log, its strip of runs and the card
  # that proposes one (ontic.command_routines.req.page and req.approval).
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Activity, Stamp}
  alias Ontic.CommandRoutines.Run
  alias OnticWeb.Components.CommandComponents

  @now ~U[2026-12-26 09:00:00.000000Z]
  @start ~U[2026-12-26 04:47:00.000000Z]
  @finish ~U[2026-12-26 05:20:00.000000Z]

  setup do
    Stamp.configure(%{"zone" => "Etc/UTC", "clock" => "24"})
    :ok
  end

  defp run(attrs) do
    struct!(
      Run,
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          routine_id: "0192f0c4-0000-7000-8000-000000000001",
          name: "Nightly tests",
          script: "make test",
          folder: "~/dev/app",
          trigger: "scheduled",
          time_limit_minutes: 240,
          started_at: @start
        },
        Map.new(attrs)
      )
    )
  end

  defp ended(outcome, attrs \\ %{}),
    do: run(Map.merge(%{outcome: outcome, finished_at: @finish}, Map.new(attrs)))

  defp doc(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp has?(html, selector), do: html |> LazyHTML.query(selector) |> Enum.any?()

  defp attributes(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp text(html, selector),
    do: html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp line(run, attrs \\ %{}) do
    assigns =
      Map.merge(%{run: run, now: @now, line: nil, updating?: false, short: false}, Map.new(attrs))

    html =
      doc(~H"""
      <CommandComponents.state_line
        run={@run}
        now={@now}
        line={@line}
        updating?={@updating?}
        short={@short}
        id="s"
      />
      """)

    {text(html, "#s"), attributes(html, "[data-lamp]", "data-lamp") |> hd()}
  end

  @tag spec: "ontic.command_routines.req.page"
  test "each state reads in words and wears its lamp" do
    waiting = run(attempt: 2, exit_code: 7, retry_at: ~U[2026-12-26 09:05:00.000000Z])

    for {run, words, lamp} <- [
          {nil, "Not run yet", "quiet"},
          {run(started_at: nil), "Starting", "live"},
          {run(pid: 1, stop_requested_at: @now), "Stopping. It gets 30 seconds to clean up",
           "live"},
          {waiting, "Try 1 failed with exit code 7. Next try at 09:05", "quiet"},
          {%{waiting | exit_code: nil}, "Try 1 failed. Next try at 09:05", "quiet"},
          {ended("ok"), "Finished at 05:20 after 33 min. Nothing to report", "done"},
          {ended("ok", result: "\n## 3 suites failed\nmore"),
           "Finished at 05:20 after 33 min. 3 suites failed", "done"},
          {ended("failed", reason: "Exit code 1.", exit_code: 1, last_line: "2 failed"),
           "Failed at 05:20 after 33 min. Exit code 1: 2 failed", "stuck"},
          {ended("failed", exit_code: 127, started_at: nil),
           "Failed at 05:20. A program was not found (exit code 127)", "stuck"},
          {ended("timed_out"), "Stopped at its limit of 4 h", "stuck"},
          {ended("stopped", stopped_by: "owner"), "Stopped by you at 05:20", "quiet"},
          {ended("stopped", stopped_by: "triage-pm", reason: "Stopped by Triage PM."),
           "Stopped by Triage PM at 05:20", "quiet"},
          {ended("interrupted", reason: "This machine restarted while it ran."),
           "Interrupted at 05:20. This machine restarted while it ran", "quiet"},
          {ended("missed", started_at: nil, reason: "Missed while this machine was off"),
           "Skipped. Missed while this machine was off", "quiet"},
          {ended("a word of a later release"), "Ended at 05:20", "quiet"}
        ] do
      assert line(run) == {words, lamp}
    end

    assert line(run(started_at: nil), updating?: true) == {"Starts after the update", "live"}
  end

  @tag spec: "ontic.command_routines.req.page"
  test "a running line counts hours and shows the log's last line, and a short one leaves the output to its page" do
    started = DateTime.add(DateTime.utc_now(), -4324, :second)

    assert {"Running for 1:12:0" <> <<_second, rest::binary>>, "live"} =
             line(run(pid: 1, started_at: started), line: "suite 4 of 9")

    assert rest == " · suite 4 of 9"

    failed = ended("failed", reason: "Exit code 1.", last_line: "2 failed")
    assert {"Failed at 05:20 after 33 min. Exit code 1", _lamp} = line(failed, short: true)

    assert {"Finished at 05:20 after 33 min", _lamp} =
             line(ended("ok", result: "News"), short: true)
  end

  @tag spec: "ontic.command_routines.req.page"
  test "an exit code reads in words, and only a missing program names the folders" do
    assert CommandComponents.exit_words(1, "/bin") == {"Exit code 1.", []}

    assert CommandComponents.exit_words(127, "/usr/bin:/bin") ==
             {"A program was not found (exit code 127).", ["/usr/bin", "/bin"]}

    assert {"Ended by signal 6 (exit code 134).", []} = CommandComponents.exit_words(134, nil)

    assert {"Something killed it (exit code 137)." <> _memory, []} =
             CommandComponents.exit_words(137, nil)
  end

  @tag spec: "ontic.command_routines.req.page"
  test "a command copies with its folder, quoted where the shell needs it" do
    assert CommandComponents.copy_text(%{folder: "~/dev/app", script: "make"}) ==
             "cd ~/dev/app\nmake"

    assert CommandComponents.copy_text(%{folder: "~/it's here", script: "make"}) ==
             ~S(cd ~/'it'\''s here') <> "\nmake"

    script = "#!/usr/bin/env python3\nprint(1)"
    assert CommandComponents.copy_text(%{folder: "~", script: script}) == script
  end

  ## The log

  defp log(run, tail, attrs \\ %{}) do
    tail = Map.merge(%{text: "", more?: false, cut?: false, bytes: 0, at: nil}, Map.new(tail))
    assigns = Map.merge(%{run: run, tail: tail, now: @now}, Map.new(attrs))

    doc(~H"""
    <CommandComponents.command_log
      id="log"
      run={@run}
      tail={@tail}
      now={@now}
      earlier="earlier"
      following?={Run.open?(@run)}
    />
    """)
  end

  @tag spec: "ontic.command_routines.req.page"
  test "the log keeps each line's id while lines leave at the top and arrive at the end" do
    ids = fn text -> log(run(pid: 1), text: text) |> attributes("[data-line]", "id") end

    before = ids.("a\n\nb\n\nc\n")
    later = ids.("\nb\n\nc\nd\n")

    assert length(Enum.uniq(before)) == 5
    # Of the lines that stand in both, only the arrival is new.
    assert length(later -- before) == 1

    html = log(run(pid: 1), text: "a\n\n  b\n")
    assert html |> LazyHTML.query("#log-lines") |> LazyHTML.text() == "a\n\n  b\n"
    assert has?(html, "#log[data-following=true]")
    assert attributes(html, "#log-copy", "data-copy-from") == ["log-lines"]
    assert [path] = attributes(html, "#log-copy-path", "data-copy")
    assert String.ends_with?(path, "/1/output.log")
  end

  @tag spec: "ontic.command_routines.req.page"
  test "the log says what is missing, that nothing came, and since when" do
    ended = ended("ok")
    assert text(log(run(pid: 1, started_at: @now), []), "#log-empty") == "Nothing printed yet."
    assert text(log(ended, []), "#log-empty") == "It printed nothing."

    flooded = log(ended, text: "z\n", more?: true, cut?: true)
    assert text(flooded, "#log-cut") == "The middle of this log was left out."
    assert has?(flooded, "#log-earlier[phx-click=earlier]")
    refute has?(log(ended, text: "z\n"), "#log-earlier")

    silent = log(run(pid: 1), text: "z\n", at: DateTime.add(@now, -40, :minute))
    assert text(silent, "#log-silent") == "No output for #{Activity.duration(40 * 60_000)}."
    refute has?(log(ended, text: "z\n", at: @start), "#log-silent")

    refute has?(
             log(run(pid: 1), text: "z\n", at: DateTime.add(@now, -29, :minute)),
             "#log-silent"
           )
  end

  @tag spec: "ontic.command_routines.req.page"
  test "a line of a megabyte is cut and says by how much" do
    html = log(ended("ok"), text: String.duplicate("x", 1_000_000) <> "\nend\n")
    lines = LazyHTML.query(html, "[data-line]")

    assert Enum.count(lines) == 2
    assert byte_size(LazyHTML.text(lines)) < 2_100
    assert LazyHTML.text(lines) =~ "998000 more characters"
  end

  ## The strip

  @tag spec: "ontic.command_routines.req.page"
  test "the strip draws the last runs oldest first, each with a shape and a title of its own" do
    states = ~w(ok failed timed_out stopped interrupted missed)
    runs = [run(pid: 1) | Enum.map(states, &ended/1)]
    assigns = %{runs: runs, now: @now, current: hd(runs).id}

    html =
      doc(~H"""
      <CommandComponents.run_strip id="strip" runs={@runs} now={@now} current={@current} />
      """)

    assert attributes(html, "#strip a", "data-state") ==
             Enum.reverse(states) ++ ["running"]

    assert attributes(html, "#strip a", "href") == runs |> Enum.reverse() |> Enum.map(&Run.path/1)

    shapes = attributes(html, "#strip a > i", "class")
    assert Enum.uniq(shapes) == shapes

    assert "Failed at 05:20 after 33 min" in attributes(html, "#strip a", "title")
    assert attributes(html, "#strip a", "title") == attributes(html, "#strip a", "aria-label")
    assert attributes(html, "#strip a[aria-current=true]", "data-state") == ["running"]
    refute has?(html, "#strip-open")
  end

  @tag spec: "ontic.command_routines.req.page"
  test "the strip keeps to its size, draws nothing without runs and opens the list on the phone" do
    assigns = %{runs: for(_ <- 1..20, do: ended("ok")), now: @now}

    html =
      doc(~H"""
      <CommandComponents.run_strip id="strip" runs={@runs} max={14} now={@now} open="open_runs" />
      <CommandComponents.run_strip id="none" runs={[]} now={@now} open="open_runs" />
      """)

    assert html |> LazyHTML.query("#strip a") |> Enum.count() == 14
    assert text(html, "#strip-open[phx-click=open_runs]") == "20 runs"
    refute has?(html, "#none")
  end

  ## The approval card

  @tag spec: "ontic.command_routines.req.approval"
  test "a proposal shows the whole script, where it runs, with what and who hears" do
    script = Enum.map_join(1..60, "\n", &"echo step #{&1}")

    assigns = %{
      now: @now,
      payload: %{
        "runs" => "command",
        "name" => "Nightly tests",
        "script" => script,
        "folder" => "~/dev/app",
        "environment" => "CI=1\nPATH=$HOME/go/bin:$PATH",
        "cron" => "47 4 * * *",
        "time_limit_minutes" => 90,
        "retries" => 2,
        "retry_minutes" => 5,
        "agent_id" => "a",
        "agent_name" => "Triage PM",
        "instruction" => "Fix it if it is ours.",
        "reason" => "Nobody hears of red nights."
      }
    }

    html =
      doc(~H"""
      <CommandComponents.command_proposal id="p" payload={@payload} who="Triage PM" at={@now}>
        <:actions><button id="approve">Approve</button></:actions>
      </CommandComponents.command_proposal>
      <CommandComponents.command_proposal
        id="q"
        payload={%{"script" => "make", "cron" => nil}}
        who="Triage PM"
        at={@now}
      />
      """)

    assert html |> LazyHTML.query("#p-script") |> LazyHTML.text() == script
    assert text(html, "#p-lines") == "60 lines"

    assert text(html, "#p-facts") ==
             "Daily at 04:47 · Tells Triage PM · Stops after 1 h 30 min · Tries 2 more times, 5 min apart"

    assert text(html, "#p") =~ "Folder ~/dev/app"
    assert text(html, "#p-environment") == "CI=1 PATH=$HOME/go/bin:$PATH"
    assert text(html, "#p-reason") == "Nobody hears of red nights."
    assert text(html, "#p-instruction") == "They will be asked to: Fix it if it is ours."
    assert text(html, "#p-rule") =~ "After this it runs on its schedule"
    assert has?(html, "#p-controls #approve")

    assert text(html, "#q-facts") ==
             "Only when started · Tells you on Home · Stops after 4 h · No retries"

    assert text(html, "#q-rule") ==
             "Runs as you, with your logins. After this your agents can start it without asking again."

    refute has?(html, "#q-controls")
    refute has?(html, "#p-unscreened")
  end

  @tag spec: "ontic.command_routines.req.approval"
  test "a proposal crosses a link with the names of its environment alone, and says when nobody screened it" do
    hold = %Ontic.Holds.Hold{
      ref: "h-1",
      kind: :routine_proposal,
      payload: %{
        "runs" => "command",
        "script" => "make",
        "environment" => "CI=1\nCOLOR=teal",
        "unscreened" => true
      }
    }

    %{"payload" => payload} = OnticWeb.Peer.OperatorController.hold_json(hold)
    assert payload == %{hold.payload | "environment" => "CI\nCOLOR"}

    assigns = %{now: @now, payload: payload}

    html =
      doc(~H"""
      <CommandComponents.command_proposal
        id="p"
        payload={@payload}
        from="barn"
        who="Triage PM"
        at={@now}
      />
      """)

    assert text(html, "#p") =~ "Environment, names only CI COLOR"
    assert text(html, "#p-unscreened") == "Not screened for secrets."
  end
end
