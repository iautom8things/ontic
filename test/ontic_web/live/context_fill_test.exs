defmodule OnticWeb.ContextFillTest do
  # How full the context is, beside a thread, in Logs, in Session info and on a session's page.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.context_fill"

  import Phoenix.LiveViewTest

  alias Ontic.{FakeHarness, Repo, Runtime}
  alias Ontic.Sessions.{Fill, Session}
  alias Ontic.ToolsHelpers
  alias OnticWeb.Components.ContextFill

  setup :register_and_log_in_owner

  @full %{
    "used" => 108_400,
    "window" => 200_000,
    "input" => 9_210,
    "cached" => 96_400,
    "output" => 2_790,
    "auto_compact_at" => 180_000,
    "at" => "2027-01-02T11:00:00Z"
  }

  defp section(fill, more \\ []) do
    given = [fill: Fill.read(%{fill: fill}), open: true, harness: :codex, target: nil]
    (&ContextFill.workbench/1) |> render_component(given ++ more) |> LazyHTML.from_fragment()
  end

  defp words(html, selector) do
    html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  defp there?(html, selector), do: html |> LazyHTML.query(selector) |> Enum.any?()

  test "a threshold that the program names has a tick, and the room left is up to it" do
    html = section(@full)
    assert words(html, "#workbench-context-toggle") == "Context 108k / 200k"
    assert there?(html, "#workbench-context-meter [data-mark][style='left: 90.0%']")

    assert words(html, "#workbench-context-parts") ==
             "Input 9,210 Cached 96,400 Output 2,790 Headroom 71,600 Auto-compacts at 180,000"
  end

  test "a compaction that was seen is history and has no tick" do
    html = section(%{"used" => 242_900, "window" => 258_400, "last_auto" => 246_880})
    refute there?(html, "[data-mark]")
    assert there?(html, "#workbench-context-meter[data-tone=stuck]")

    assert words(html, "#workbench-context-parts") ==
             "Used 242,900 Headroom 15,500 Last auto-compacted at 246,880 Codex reports the total only."
  end

  test "without a window there is no meter, and before a reply nothing to open" do
    html = section(%{"used" => 142_300})
    assert words(html, "#workbench-context-toggle") == "Context 142k used"
    refute there?(html, "[role=meter]")

    assert words(html, "dl") ==
             "Used 142,300 Headroom Window not reported Auto-compact Not reported"

    html = section(%{})
    assert words(html, "section") == "Context After the first reply"
    refute there?(html, "button")
    assert words(section(%{"at" => @full["at"]}), "section") == "Context After the next reply"
  end

  test "a thread shows it live, in the workbench, in Logs and in Session info", %{conn: conn} do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    s = ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    usage = %{"input" => 18_400_000, "output" => 41_000}
    session = Repo.get!(Session, id)
    session |> Ecto.Changeset.change(fill: @full, usage: usage) |> Repo.update!()

    {:ok, view, _html} = live(conn, "/chat/triage-pm")
    render_hook(view, "open_workbench", %{"id" => nil})
    assert has_element?(view, "#workbench-context-toggle", "108k / 200k")
    refute has_element?(view, "#workbench-context-parts")
    view |> element("#workbench-context-toggle") |> render_click()
    assert has_element?(view, "#workbench-context-parts", "9,210")

    # The row has it only once the turn ends.
    fill = %{@full | "used" => 184_000, "at" => "2027-01-02T11:05:00Z"}

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Runtime.topic(id),
      {:session, id, {:fill, fill}}
    )

    assert has_element?(view, "#workbench-context-meter[data-tone=stuck]")
    assert has_element?(view, "#workbench-context-toggle", "184k / 200k")
    assert has_element?(view, "#workbench-context-parts", "Auto-compacts at")

    render_click(view, "inspect_tab", %{"tab" => "context"})
    assert has_element?(view, "#context-window", "92% full")
    assert has_element?(view, "#context-window", "184,000 of 200,000 tokens")
    assert has_element?(view, "#context-total", "18.4M in, 41k out")

    assert has_element?(
             view,
             "#context-session-actions + #context-window + #context-total + #context-compactions"
           )

    render_click(view, "info")
    assert has_element?(view, "#session-info-context", "184,000 of 200,000, 92%")

    {:ok, page, _html} = live(conn, "/sessions/" <> id)
    assert has_element?(page, "#record-context", "108,400 of 200,000, 54%")
  end
end
