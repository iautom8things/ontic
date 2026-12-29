defmodule Ontic.Artifacts.CaptureTest do
  # What each provider's publish reads as (ontic.artifacts.capture), over the
  # events and the raw calls a turn hands Ontic.Turns.artifacts/2.
  use ExUnit.Case, async: true

  @moduletag :context

  alias Ontic.Artifacts.Capture
  alias Ontic.Turns

  @uuid "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d"

  # The turn's artifacts for `{name, input, output}` calls, in order.
  defp made(calls, folder \\ nil) do
    calls =
      for {{name, input, output}, i} <- Enum.with_index(calls), do: {"c#{i}", name, input, output}

    events =
      for {id, name, _input, _output} <- calls,
          event <- [
            {:tool_started, %{call_id: id, name: name, kind: :tool}},
            {:tool_updated, %{call_id: id, status: :completed, summary: ""}}
          ],
          do: event

    raw =
      for {id, _name, input, output} <- calls, into: %{} do
        {id,
         %{input: input, output: if(is_binary(output), do: output, else: Jason.encode!(output))}}
      end

    Turns.artifacts(events, raw, folder)
  end

  describe "Exoterm" do
    @tag spec: "ontic.artifacts.capture"
    test "a publish and its update through MCP are one artifact at the newest version" do
      page = &%{id: @uuid, url: "/artifacts/#{@uuid}", title: &1, version: &2}

      assert [artifact] =
               made([
                 {"mcp__exoterm_artifacts__artifact_publish",
                  %{"type" => "markdown", "title" => "Plan", "description" => "The  plan"},
                  page.("Plan", 1)},
                 {"mcp__exoterm-artifacts__artifact_update",
                  %{"id" => @uuid, "type" => "markdown"}, page.("Plan B", 2)}
               ])

      assert artifact == %{
               provider: "exoterm",
               content_type: "markdown",
               url: "https://exoterm.dev/artifacts/#{@uuid}",
               external_id: @uuid,
               title: "Plan B",
               version: 2,
               summary: "The plan"
             }
    end

    @tag spec: "ontic.artifacts.capture"
    test "the CLI's publish is read from the URL it prints, in a shell of any harness" do
      command = ~s(cd /x && exoterm artifacts publish /x/report.html --title "Poller report")

      for shell <- ["Bash", "exec_command"] do
        assert [artifact] =
                 made([
                   {shell, %{"command" => command}, "https://exoterm.dev/artifacts/#{@uuid}\n"}
                 ])

        assert %{
                 provider: "exoterm",
                 content_type: "html",
                 path: "/x/report.html",
                 external_id: @uuid,
                 title: "Poller report"
               } = artifact
      end
    end

    @tag spec: "ontic.artifacts.capture"
    test "a relative path starts where the session works or the command went, and joins its file" do
      publish = fn command ->
        [
          {"Write", %{"file_path" => "/srv/app/plans/report.html", "content" => "<p>Up</p>"}, ""},
          {"Bash", %{"command" => command}, "https://exoterm.dev/artifacts/#{@uuid}\n"}
        ]
      end

      for {command, folder} <- [
            {"exoterm artifacts publish plans/report.html", "/srv/app"},
            {"exoterm artifacts publish ./report.html", "/srv/app/plans"},
            {"cd plans && exoterm artifacts publish report.html", "/srv/app"},
            {"cd /srv && cd 'app/plans'; exoterm artifacts publish report.html", nil}
          ] do
        assert [%{provider: "exoterm", path: "/srv/app/plans/report.html", summary: "Up"}] =
                 made(publish.(command), folder)
      end

      # Each publish of a command stands where the last `cd` before it went.
      both =
        "cd /srv/a && exoterm artifacts publish report.html && cd ../b && exoterm artifacts publish report.html"

      other = "https://exoterm.dev/artifacts/#{Ecto.UUID.generate()}"
      printed = "https://exoterm.dev/artifacts/#{@uuid}\n#{other}\n"

      assert [%{path: "/srv/a/report.html"}, %{path: "/srv/b/report.html", url: ^other}] =
               made([{"Bash", %{"command" => both}, printed}], "/srv/app")

      # What the shell fills in is unknown, so the page stands without its file.
      assert [%{provider: "file"}, %{provider: "exoterm"} = page] =
               made(publish.("exoterm artifacts publish $OUT/report.html"), "/srv/app")

      refute is_map_key(page, :path)
    end
  end

  @tag spec: "ontic.artifacts.scratch"
  test "an answer links to a page by its path, also to a place in it, and never by naming it" do
    answer = """
    [Read](/tmp/plan.html#results), [again](file:///tmp/a%20b.html?theme=dark "Dark") and
    [once more](</tmp/plan.html>). I looked at `/tmp/dark.html`, [the notes](/tmp/notes.md)
    and [the site](https://example.org/tmp/x.html).
    """

    assert Capture.linked(answer) == ["/tmp/plan.html", "/tmp/a b.html"]
  end

  describe "Claude Artifacts" do
    @tag spec: "ontic.artifacts.capture"
    test "a republish keeps the share token and drops the version it did not name" do
      url = "https://claude.ai/artifact/poller-chart"

      assert [artifact] =
               made([
                 {"Artifact", %{"file_path" => "/x/chart.html"},
                  "Published version 1 at #{url}?sk=abc123"},
                 {"Artifact", %{"file_path" => "/x/chart.html", "action" => "update"},
                  "Updated #{url}."},
                 {"Artifact", %{"action" => "list"}, url}
               ])

      assert artifact == %{
               provider: "claude_artifact",
               content_type: "html",
               path: "/x/chart.html",
               url: url <> "?sk=abc123",
               external_id: "poller-chart"
             }
    end
  end

  describe "Codex Sites" do
    @tag spec: "ontic.artifacts.capture"
    test "a saved version with no URL and its deploy are one site" do
      for prefix <- ["mcp__codex_apps__sites_", "mcp__codex_apps__sites__"] do
        assert [site] =
                 made([
                   {prefix <> "save_site_version", %{"project_id" => "site_1"},
                    %{version: %{id: "v_1"}, commit_sha: "abc"}},
                   {prefix <> "deploy_site_version", %{"project_id" => "site_1"},
                    %{
                      site: %{title: "Poller board"},
                      url: "https://poller.example.site",
                      version_number: 4
                    }}
                 ])

        assert site == %{
                 provider: "codex_site",
                 content_type: "site",
                 url: "https://poller.example.site",
                 external_id: "site_1",
                 title: "Poller board",
                 version: 4
               }
      end
    end
  end

  describe "parts and files" do
    @tag spec: "ontic.artifacts.capture"
    test "a shown widget and chart carry their call, and a draft is nothing" do
      html = %{"kind" => "html", "spec" => %{"title" => "Layout", "html" => "<p>hi</p>"}}
      chart = %{"kind" => "chart", "spec" => %{"title" => "Polls", "mark" => "bar"}}
      shown = &%{shown: "Shown", part_ref: "p-" <> String.duplicate(&1, 16), source: nil}

      assert [
               %{provider: "widget", content_type: "html", title: "Layout", call_id: "c0"},
               %{provider: "chart", content_type: "chart", title: "Polls", call_id: "c2"}
             ] =
               made([
                 {"thread.show_part", html, shown.("a")},
                 {"thread.show_part", Map.put(html, "draft", true), %{shown: "Draft only"}},
                 {"mcp__ontic__thread_show_part", chart, shown.("b")}
               ])
    end

    @tag spec: "ontic.artifacts.part_preview"
    test "a widget's file published later is the page, with no call to read the widget from" do
      widget = %{
        provider: "widget",
        content_type: "html",
        path: "/x/r.html",
        source: %{"path" => "/x/r.html", "sha256" => "s"},
        call_id: "c-1",
        part_ref: "p-1",
        session_id: "one"
      }

      page = %{
        provider: "exoterm",
        content_type: "html",
        path: "/x/r.html",
        url: "https://exoterm.dev/artifacts/e",
        external_id: "e",
        session_id: "two"
      }

      assert Capture.same?(widget, page)
      # The part stays named, so it is not listed again as an older widget.
      published = Map.put(page, :part_ref, "p-1")
      assert Capture.merge(widget, page) == published
      assert Capture.merge(page, widget) == published
    end
  end
end
