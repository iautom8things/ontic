defmodule OnticWeb.ThreadShowFileTest do
  # Files an agent showed with thread.show_file stand in the reply flow
  # where the call ran, read where they lie: a bar with the path, the range,
  # the language and Copy over the lines, and the fence's fold past 30
  # lines.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2]

  alias Ontic.{FakeHarness, Repo, Runtime, Tools}
  alias Ontic.Sessions.Session
  alias Ontic.ToolsHelpers

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    paths = Ontic.Env.fetch!(Ontic.Paths)

    ToolsHelpers.put_env(
      Ontic.Paths,
      Keyword.put(paths, :state, Ontic.TestTmp.dir!("shown-state"))
    )

    FakeHarness.setup(keep_paths: true)

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    repo = Ontic.TestTmp.dir!("shown-repo")
    File.mkdir_p!(Path.join(repo, "lib"))
    long = Path.join(repo, "lib/long.ex")
    short = Path.join(repo, "lib/short.ex")
    File.write!(long, Enum.map_join(1..120, "", &"  # long line #{&1}\n"))
    File.write!(short, "defmodule Short do\n  def hi, do: :hi\nend\n")

    %{s: seeded, long: long, short: short}
  end

  defp history(long, short) do
    # At noon, so that no day divider falls between two of the messages.
    at = ~U[2026-12-05 12:00:00Z]
    iso = &DateTime.to_iso8601(DateTime.add(at, &1))

    output =
      Jason.encode!(%{
        shown: "Shown to Owner: 2 files, 103 lines. Do not repeat their text.",
        files: [
          %{path: long, name: "lib/long.ex", lines: "1-100"},
          %{path: short, name: "lib/short.ex", lines: "1-3"}
        ]
      })

    [
      %{message_id: "u-1", role: :user, text: "Show me both files", tools: [], at: iso.(0)},
      %{
        message_id: "a-1",
        role: :assistant,
        text: "Here they are.",
        at: iso.(2),
        tools: [
          %{
            call_id: "c-show",
            name: "mcp__ontic__thread.show_file",
            input: %{
              "files" => [
                %{"path" => "lib/long.ex", "lines" => "1-100"},
                %{"path" => "lib/short.ex"}
              ]
            },
            output: output,
            started_at: iso.(3),
            ended_at: iso.(3)
          }
        ]
      },
      %{message_id: "a-2", role: :assistant, text: "The long one folds.", tools: [], at: iso.(4)}
    ]
  end

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()

  defp text_at(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

  @tag spec: "ontic.web.threads.req.shown_files"
  test "the shown files stand inline after the message that showed them, with path, range, language, Copy and the fold",
       %{conn: conn, s: s, long: long, short: short} do
    FakeHarness.put_env(FakeHarness, history: history(long, short))
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    d = doc(view)

    # In the reply flow, between the two messages, not only in the drawer.
    ids = d |> LazyHTML.query("#entries > [id]") |> LazyHTML.attribute("id")
    at = Enum.find_index(ids, &(&1 == "entry-files-c-show"))
    assert at && Enum.at(ids, at - 1) == "entry-msg-a-1"
    assert Enum.at(ids, at + 1) == "entry-msg-a-2"
    refute has_element?(view, "#evidence-drawer")

    long_block = "#files-c-show-0"
    assert text_at(d, long_block <> " [data-path]") == "lib/long.ex"
    assert text_at(d, long_block <> " [data-range]") =~ "lines 1-100 of 120"
    assert text_at(d, long_block <> " [data-lang]") =~ "elixir"
    assert has_element?(view, long_block <> " button[data-copy-code]", "Copy")
    assert has_element?(view, long_block <> " pre code.language-elixir")

    # Past 30 lines it shows 20 and Show all.
    assert has_element?(view, long_block <> "[data-long]")
    assert has_element?(view, long_block <> " button[data-show-all]", "Show all 100 lines")
    assert d |> LazyHTML.query(long_block <> " .l") |> Enum.count() == 100
    assert d |> LazyHTML.query(long_block <> " .l.md-x") |> Enum.count() == 80
    assert text_at(d, long_block <> " .l:first-child") =~ "# long line 1"

    short_block = "#files-c-show-1"
    assert text_at(d, short_block <> " [data-range]") =~ "3 lines"
    refute has_element?(view, short_block <> "[data-long]")
    refute has_element?(view, short_block <> " [data-show-all]")
    assert text_at(d, short_block) =~ "def hi, do: :hi"

    # A file alone keeps no room beside the text (ontic.web.threads.req.workbench_place).
    refute has_element?(view, "#thread[data-workbench]")

    # Beside the thread it reads whole.
    render_hook(view, "open_workbench", %{"id" => "files-c-show-0"})
    render_async(view)
    whole = "#workbench-file #wb-files-c-show-0"

    assert has_element?(
             view,
             "#thread-workbench[data-state=open] #{whole} [data-path]",
             "long.ex"
           )

    assert doc(view) |> LazyHTML.query(whole <> " .l:not(.md-x)") |> Enum.count() == 100
    refute has_element?(view, whole <> " [data-show-all]")
    render_click(element(view, "#workbench-back"))
    assert has_element?(view, "#workbench-show-rows", "lib/short.ex")
    refute has_element?(view, "#workbench-rows")
    render_hook(view, "close_workbench", %{})

    # The run still counts the call in its evidence row.
    assert has_element?(view, "#entry-run-c-show a[id$=-evidence]", "1 command")

    # A file gone since reads as a quiet line where its block stood.
    File.rm!(short)
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    assert text_at(doc(view), short_block) =~ "Could not show lib/short.ex: no such file."
  end

  @tag spec: [
         "ontic.web.threads.req.shown_files",
         "ontic.tools.shared_list",
         "ontic.tools.shared_write"
       ]
  test "shared files identify their writer, track replacements, and note disk changes", %{
    conn: conn,
    s: s,
    short: short
  } do
    File.mkdir_p!(Path.join(Path.dirname(Path.dirname(short)), ".git"))
    ref = "bw-example"

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Set up a worker with its own mark", fn _ ->
        {:ok,
         Repo.insert!(%Ontic.Workers.Worker{
           ticket_ref: ref,
           title: "Review the draft",
           board: "triage",
           repo: "owner/repo",
           status: :started,
           stage: :started,
           icon_shape: "cloud",
           icon_hue: "teal"
         })}
      end)

    worker =
      ToolsHelpers.session!(s.worker, kind: :worker, ticket_ref: ref, project_id: s.triage.id)

    args = %{"name" => "review.md", "text" => "First draft\n"}
    assert {:ok, %{path: path}} = Tools.call(ToolsHelpers.ctx(worker), "shared.write", args)

    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    ctx = ToolsHelpers.ctx(Repo.get!(Session, id))

    assert {:ok, %{files: [%{written_by: "The bw-example worker"}]}} =
             Tools.call(ctx, "shared.list", %{})

    assert {:ok, shown} = Tools.call(ctx, "thread.show_file", %{"files" => [path, short]})
    assert [%{name: "shared/review.md"}, %{name: "lib/short.ex"}] = shown.files

    [prompt, reply, follow_up] = history(path, short)
    [show] = reply.tools

    FakeHarness.put_env(FakeHarness,
      history: [prompt, %{reply | tools: [%{show | output: Jason.encode!(shown)}]}, follow_up]
    )

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    assert text_at(doc(view), "#files-c-show-0 [data-path]") == "shared/review.md"

    assert has_element?(
             view,
             "#files-c-show-0 [data-shared-writer] [data-who=pick]",
             "The bw-example worker"
           )

    refute has_element?(view, "#files-c-show-1 [data-shared-writer]")

    File.write!(path, "A new draft\n")
    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)

    assert has_element?(
             view,
             "#files-c-show-0 [data-shared-writer]",
             "Changed since it was shared."
           )

    other =
      ToolsHelpers.session!(s.worker,
        kind: :worker,
        ticket_ref: "bw-other",
        project_id: s.triage.id
      )

    assert {:ok, %{replaced: replaced}} =
             Tools.call(ToolsHelpers.ctx(other), "shared.write", %{args | "text" => "Next draft"})

    assert replaced =~ "Replaced the version The bw-example worker wrote"
  end
end
