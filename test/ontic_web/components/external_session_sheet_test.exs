defmodule OnticWeb.ExternalSessionSheetTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.one_socket"

  import Phoenix.LiveViewTest

  alias Ontic.Harness.History.Claude
  alias OnticWeb.ExternalSessionSheet

  @at "2026-12-18T11:00:00Z"

  setup :register_and_log_in_owner

  defp fixture_roots! do
    base = Ontic.TestTmp.dir!("ext-sheet")
    claude_home = Path.join(base, "claude")
    codex_home = Path.join(base, "codex")
    cwd = Path.join(base, "sample-repo")
    File.mkdir_p!(cwd)

    claude_id = "ext-sheet-claude-#{System.unique_integer([:positive])}"

    claude_path =
      Path.join([claude_home, "projects", Claude.project_dir(cwd), "#{claude_id}.jsonl"])

    File.mkdir_p!(Path.dirname(claude_path))

    File.write!(claude_path, [
      Jason.encode!(%{
        type: "user",
        uuid: "u-1",
        sessionId: claude_id,
        cwd: cwd,
        timestamp: @at,
        message: %{role: "user", content: "Investigate thread scroll jank"}
      }) <> "\n",
      Jason.encode!(%{
        type: "assistant",
        timestamp: @at,
        message: %{
          id: "a-1",
          role: "assistant",
          content: [%{type: "text", text: "Checking now."}]
        }
      }) <> "\n"
    ])

    codex_id = "ext-sheet-codex-#{System.unique_integer([:positive])}"

    codex_path =
      Path.join([
        codex_home,
        "sessions",
        "2026",
        "12",
        "18",
        "rollout-2026-12-18-#{codex_id}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(codex_path))

    File.write!(codex_path, [
      Jason.encode!(%{
        type: "session_meta",
        timestamp: @at,
        payload: %{id: codex_id, cwd: cwd, originator: "codex_cli_rs"}
      }) <> "\n",
      Jason.encode!(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          role: "user",
          content: [%{type: "input_text", text: "Fix Codex diff scope"}]
        }
      }) <> "\n"
    ])

    roots = %{
      claude: [%{name: "personal", home: claude_home, domain: :personal}],
      codex: [%{name: "personal", home: codex_home, domain: :personal}],
      antigravity: [],
      grok: []
    }

    %{
      roots: roots,
      claude_id: claude_id,
      claude_path: claude_path,
      codex_id: codex_id,
      codex_path: codex_path,
      cwd: cwd
    }
  end

  test "opens from ThreadLive, discovers recent external CLI sessions, filters, and attaches in 1 click",
       %{conn: conn} do
    fix = fixture_roots!()

    Ontic.TestEnv.put(ExternalSessionSheet,
      discover_opts: [roots: fix.roots],
      inspect_opts: [roots: fix.roots]
    )

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, "#rail-import-cli")

    render_hook(view, "open_import_cli", %{})
    render_async(view)

    assert has_element?(view, "#external-session-sheet-sheet")
    assert has_element?(view, "#external-session-sheet-list", "Investigate thread scroll jank")
    assert has_element?(view, "#external-session-sheet-list", "Fix Codex diff scope")

    # Filter to Codex only.
    view |> element("#external-session-sheet-harness-codex") |> render_click()
    render_async(view)
    assert has_element?(view, "#external-session-sheet-list", "Fix Codex diff scope")
    refute has_element?(view, "#external-session-sheet-list", "Investigate thread scroll jank")

    # 1-click Open in Ontic creates/attaches a native thread and navigates to /chat/<id>.
    view |> element("#external-session-sheet-attach-0") |> render_click()
    {redirect_to, _flash} = assert_redirect(view, 5_000)
    assert "/chat/" <> thread_id = redirect_to
    assert is_binary(thread_id) and byte_size(thread_id) > 0
  end

  test "manual loader inspects a transcript path and attaches cleanly", %{conn: conn} do
    fix = fixture_roots!()

    Ontic.TestEnv.put(ExternalSessionSheet,
      discover_opts: [roots: fix.roots],
      inspect_opts: [roots: fix.roots]
    )

    {:ok, view, _html} = live(conn, "/")
    render_hook(view, "open_import_cli", %{})
    render_async(view)

    view |> element("#external-session-sheet-tabs-manual") |> render_click()
    assert has_element?(view, "#external-session-sheet-manual-form")

    view
    |> form("#external-session-sheet-manual-form", %{"source" => fix.claude_path})
    |> render_submit()

    render_async(view)

    assert has_element?(
             view,
             "#external-session-sheet-manual-preview",
             "Investigate thread scroll jank"
           )

    view |> element("#external-session-sheet-manual-attach") |> render_click()
    {redirect_to, _flash} = assert_redirect(view, 5_000)
    assert "/chat/" <> _id = redirect_to
    assert {:ok, _} = ExternalSessionSheet.mount(%Phoenix.LiveView.Socket{})
  end
end
