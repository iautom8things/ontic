defmodule Ontic.ActivityTest do
  # The thread's words for tool calls (ontic.web.threads.req.activity_copy):
  # exact strings from the design's copy tables, on the uxq turns.
  use ExUnit.Case, async: true

  @moduletag :context

  alias Ontic.Activity
  alias OnticWeb.ThreadLive.Entries
  alias OnticWeb.UxqTurn

  defp settled(tool) do
    call = Activity.call(tool.name, tool.input)
    status = if tool[:error], do: :failed, else: :completed
    Map.merge(call, Activity.result(call, tool.input, tool.output, status))
  end

  @tag spec: "ontic.web.threads.req.call_detail"
  test "an incomplete result keeps both the replacement target and the premise" do
    input = %{"fact" => "f-old", "derived_from" => ["f-premise"]}
    call = Activity.call("ontology_replace", input)

    for {status, opts} <- [
          {:completed, []},
          {:completed, [truncated?: true]},
          {:failed, [truncated?: true]}
        ] do
      result = Activity.result(call, input, "{", status, opts)
      assert result.detail_incomplete?
      assert result.detail_refs == ["f-old", "f-premise"]
      assert Entries.hidden_write?(%{focus: :all, visible: ["f-old"]}, result)
      refute Entries.hidden_write?(%{focus: :all, visible: result.detail_refs}, result)
      assert Entries.hidden_write?(%{focus: :work, visible: result.detail_refs}, result)
    end
  end

  @tag spec: "ontic.web.threads.req.activity_copy"
  test "a call whose work goes on inside Grok says that Ontic cannot see it" do
    update = fn name, input ->
      %{
        "toolCallId" => "c-1",
        "rawInput" => input,
        "_meta" => %{"x.ai/tool" => %{"name" => name}}
      }
    end

    for {name, input} <- [
          {"workflow", %{"name" => "review"}},
          {"spawn_subagent", %{"prompt" => "Count the files"}},
          {"scheduler_create", %{"prompt" => "Check", "interval" => "5m"}},
          {"monitor", %{"command" => "tail -f app.log"}},
          {"run_terminal_command", %{"command" => "make serve", "background" => true}}
        ] do
      tool = Ontic.Harness.Grok.tool(update.(name, input), %{mounts: [], foreign: []})
      call = %{name: tool.name, input: tool.gate.input, output: "Started. Task id: t-1"}
      assert settled(call).hint == "Ontic cannot see inside", name
    end

    plain = %{name: "Bash", input: %{"command" => "ls"}, output: "a\nb"}
    refute settled(plain).hint == "Ontic cannot see inside"
  end

  @tag spec: "ontic.web.threads.req.code_mode_script"
  test "a Code Mode script reads as a script, and its calls name the run" do
    script = Activity.call("REPL", %{"code" => "await $`ls`"})
    assert %{verb: "Ran a script", script?: true, plumbing?: false} = script
    assert Activity.call("Poll", %{}).plumbing?

    reads =
      for file <- ~w(a.ex b.ex),
          do: Activity.call("Read", %{"file_path" => "/tmp/ontic-work/" <> file})

    find = Activity.call("Bash", %{"command" => "find . -type f"})

    assert Activity.run_text([script, find | reads]) == "Read 2 files, ran a command"
    assert Activity.named([script, find | reads]) == [find | reads]
    assert Activity.run_text([script]) == "Ran a script"
    assert Activity.run_text([script, script]) == "Ran 2 scripts"
    assert Activity.result(script, %{}, "{ ok: true }", :completed)[:hint] == nil

    # A script whose only call failed reads as that call.
    failed = Map.put(find, :status, :failed)
    assert Activity.run_text([Map.put(script, :status, :completed), failed]) == "Ran a command"
  end

  @tag spec: "ontic.web.threads.req.activity_copy"
  test "each uxq call reads as its words and what came back, never a tool name or JSON" do
    expected = [
      {"Read Jira REM-4127", "1 issue"},
      {"Searched the graph for “salesforce poller 429 backoff”", "5 hits"},
      {"Recent commits to the poller backoff code git log", "12 lines"},
      {"Read poller/backoff_strategy.ex", "33 lines"},
      {"Searched for retry_after|Retry-After|:rate_limited", "9 matches"},
      {"Poller 429 logs from the last 6 hours kubectl logs deploy/salesforce-poller", nil},
      {"Searched Datadog logs for service:salesforce-poller status:error @http.status_code:429",
       "40 results"},
      {"PR 1842 state and checks gh pr view 1842", "18 lines"},
      {"Read developer.salesforce.com/docs/platform/limits", "3 lines"},
      {"Read facts about Salesforce poller", "2 facts"},
      {"Searched Slack messages for “poller 429 in:#support-triage after:2026-11-28”",
       "6 results"},
      {"Open triage tickets bw list", "5 lines"},
      {"Listed **/salesforce/poller/**/*_test.exs", "6 files"},
      {"Ran the backoff tests mix test backoff_strategy_test.exs", "20 lines"}
    ]

    calls = Enum.map(UxqTurn.tools(1), &settled/1)
    assert Enum.map(calls, &{Activity.words(&1, :done), &1[:hint]}) == expected

    failed = Enum.at(calls, 5)
    assert failed.status == :failed
    assert failed.error == "You must be logged in to the server."
  end

  @tag spec: "ontic.web.threads.req.activity_copy"
  @tag spec: "ontic.web.threads.req.one_line_tool_rows"
  test "a run reads as one sentence, the same from Claude's, Codex's and Antigravity's stores" do
    at = DateTime.add(DateTime.utc_now(), -600)

    for messages <- [UxqTurn.messages(at), UxqTurn.codex_messages(at), UxqTurn.agy_messages(at)] do
      runs = for %{type: :run} = run <- Entries.stored(messages, []), do: run

      # One turn, one run: the calls on both sides of its middle note.
      assert Enum.map(runs, &Activity.run_text(&1.calls)) == [
               "Ran 4 commands, checked Jira, Datadog and Slack, and 6 more steps"
             ]

      assert [[:failed]] ==
               Enum.map(runs, &for(%{status: :failed} = c <- &1.calls, do: c.status))
    end
  end

  @tag spec: "ontic.web.threads.req.approval_object"
  @tag spec: "ontic.attention.index_primary_actions"
  test "full rows show every value of a list at any depth, never a count or Elixir terms" do
    assert Activity.rows(["alice@example.com", "bob@example.com"], full: true) ==
             [{"", "alice@example.com, bob@example.com", false}]

    assert Activity.rows(
             %{
               "targets" => ["lead", %{"delete" => true, "env" => "prod"}],
               "matrix" => [["a", "b"]]
             },
             full: true
           ) == [
             {"matrix.0", "a, b", false},
             {"targets.0", "lead", false},
             {"targets.1.delete", "true", false},
             {"targets.1.env", "prod", false}
           ]

    assert Activity.rows(%{"items" => [%{"a" => 1}, [1, 2]], "none" => [%{}]}, full: true) == [
             {"items.0.a", "1", false},
             {"items.1", "1, 2", false},
             {"none.0", "none", false}
           ]
  end

  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, now} = Process.info(self(), :reductions)
    now - before
  end

  @tag spec: "ontic.web.threads.req.linear_scanners"
  @tag spec: "ontic.web.threads.scenario.long_text_scans_linear"
  test "an error line of spaces reads in one pass, and a label from a long prompt stops at 120 characters" do
    line = &("Failed" <> String.duplicate(" ", &1) <> "(x)y")
    read = &Activity.error_line(&1, nil)

    assert reductions(fn -> read.(line.(100_000)) end) /
             reductions(fn -> read.(line.(10_000)) end) < 20

    assert Activity.error_line("Could not connect (timeout)", nil) == "Could not connect."

    call =
      Activity.call("Task", %{"prompt" => String.duplicate("Find the poller's owner. ", 4_000)})

    assert "Delegated: " <> what = call.verb
    assert String.length(what) == 120
    assert String.ends_with?(what, "…")
    refute what =~ "  "
  end

  @tag spec: "ontic.web.threads.req.activity_copy"
  test "the routine tools read as what they did" do
    for {tool, input, words} <- [
          {"propose_command", %{"name" => "Nightly tests"}, "Proposed a command Nightly tests"},
          {"list", %{}, "Listed routines"},
          {"read", %{"routine_id" => "r"}, "Read a routine"},
          {"read", %{"run_id" => "r"}, "Read a run"},
          {"control", %{"action" => "run"}, "Started a routine"},
          {"control", %{"action" => "stop"}, "Stopped a routine"},
          {"control", %{"action" => "pause"}, "Paused a routine"},
          {"control", %{"action" => "resume"}, "Resumed a routine"}
        ] do
      call = Activity.call("mcp__ontic__routines_" <> tool, input)
      assert call.tool == "routines." <> tool
      assert Activity.words(call, :done) == words
      assert call.write? == tool in ["propose_command", "control"]
    end
  end

  @tag spec: "ontic.web.threads.req.activity_copy"
  test "a call that has not run never reads as done, whatever the tool" do
    post = %{"channel" => "#general"}
    push = %{"command" => "git push origin main", "description" => "Push the branch"}

    for {tool, input, waits, denied} <- [
          {"mcp__annex__slack_post_message", post, "Wants to send Slack", "Did not send Slack"},
          {"Bash", push, "Wants to push the branch", "Did not run: Push the branch"},
          {"Bash", Map.delete(push, "description"), "Wants to run git push origin",
           "Did not run git push origin"},
          {"Read", %{"file_path" => "/app/notes.md"}, "Wants to read", "Did not read"},
          {"Write", %{"file_path" => "/app/notes.md", "content" => "x"}, "Wants to write",
           "Did not write"},
          {"WebSearch", %{"query" => "elixir"}, "Wants to search the web",
           "Did not search the web"}
        ] do
      call = Activity.call(tool, input)

      for status <- [:held, :waiting],
          do: assert(Activity.verb(Map.put(call, :status, status)) =~ waits)

      assert Activity.verb(Map.put(call, :status, :denied)) =~ denied
      assert Activity.verb(Map.put(call, :status, :completed)) == call.verb
    end

    # Every tool's past form is known, so none reads "Wants to sent".
    builtins =
      ~w(Bash Read Write Edit MultiEdit Grep Glob LS WebSearch WebFetch Task TodoWrite sleep Other)

    ontic = for %{name: name} <- Ontic.Tools.all(), do: "mcp__ontic__" <> name

    for tool <- builtins ++ ontic do
      call = tool |> Activity.call(%{}) |> Map.put(:status, :denied)
      done = call.verb |> String.split() |> hd() |> String.downcase()

      now =
        call |> Activity.verb() |> String.replace_prefix("Did not ", "") |> String.split() |> hd()

      assert now != done or done in ~w(read set), "#{tool} reads #{Activity.verb(call)}"
    end

    # A step that did not run is no clause of a run's line.
    read = "Read" |> Activity.call(%{"file_path" => "/app/a.md"}) |> Map.put(:status, :completed)
    denied = "mcp__annex__slack_post_message" |> Activity.call(post) |> Map.put(:status, :denied)
    assert Activity.run_text([read, denied]) == Activity.run_text([read])
    assert Activity.run_text([denied, denied]) == "2 steps did not run"
  end

  @tag spec: "ontic.web.threads.req.activity_copy"
  test "a duration reads in hours from an hour on" do
    minute = 60_000

    for {ms, words} <- [
          {102_000, "1:42"},
          {12 * minute, "12 min"},
          {59 * minute + 29_999, "59 min"},
          {59 * minute + 30_000, "1 h"},
          {179 * minute, "2 h 59 min"},
          {180 * minute, "3 h"}
        ],
        do: assert(Activity.duration(ms) == words)
  end

  @tag spec: "ontic.tools.wire_names"
  @tag spec: "ontic.tools.scn.thread_reads_both_names"
  test "an Ontic tool reads the same by its dotted or its wire name, on every harness's form" do
    for {dotted, wire, input} <- [
          {"ontology.search", "ontology_search", %{"q" => "poller"}},
          {"helpers.ask", "helpers_ask", %{"brief" => "Check it.", "harness" => "antigravity"}},
          {"look.set_tokens", "look_set_tokens", %{}},
          {"archive.read_chunk", "archive_read_chunk", %{"chunk" => 0}},
          {"sources.search", "sources_search", %{"q" => "poller"}}
        ] do
      stored = Activity.call("mcp__ontic__" <> dotted, input)

      for name <- ["mcp__ontic__" <> wire, "mcp_ontic_" <> wire, "mcp_ontic_" <> dotted] do
        call = Activity.call(name, input)
        assert call.tool == dotted, "#{name} reads as #{call.tool}"

        assert Map.take(call, [:verb, :clause, :icon]) ==
                 Map.take(stored, [:verb, :clause, :icon])
      end
    end
  end
end
