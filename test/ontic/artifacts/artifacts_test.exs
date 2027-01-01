defmodule Ontic.ArtifactsTest do
  # The Artifacts pane's rows by scope, search and previews
  # (ontic.artifacts), over nodes the turn check links.
  use Ontic.RuntimeCase, async: true

  @moduletag :context

  alias Ontic.{Artifacts, Projects, Repo, Threads, Turns}
  alias Ontic.Artifacts.{Exoterm, KeptInputs}
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Sessions.Session
  alias OnticWeb.PartComponents

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest, only: [render_component: 2]

  defmodule Reader do
    @behaviour Exoterm
    @impl Exoterm
    def read("gone"), do: {:error, "Exoterm has no such page for you."}
    def read(id), do: {:ok, %{source: "# Page #{id}", type: "markdown", version: 3}}
  end

  defp session!(agent, attrs \\ %{}) do
    Repo.insert!(
      struct!(
        %Session{
          agent_id: agent.id,
          agent_version_id: Ontic.Agents.current_version(agent).id,
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "work",
          domain: :work,
          project_id: agent.project_id,
          status: :ended,
          started_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  defp made!(session, seq, name, input, output) do
    id = "c-#{System.unique_integer([:positive])}"

    events = [
      {:tool_started, %{call_id: id, name: name, kind: :tool}},
      {:tool_updated, %{call_id: id, status: :completed, summary: ""}}
    ]

    Turns.check(session, seq, events, %{id => %{input: input, output: Jason.encode!(output)}})
  end

  defp names(rows), do: rows |> Enum.map(& &1.name) |> Enum.sort()

  defp page(title),
    do: %{id: Ecto.UUID.generate(), url: "/artifacts/#{Ecto.UUID.generate()}", title: title}

  @publish "mcp__exoterm-artifacts__artifact_publish"

  describe "scopes" do
    @tag spec: "ontic.artifacts.scopes"
    test "a shared URL keeps separate titles and ignores cross-domain memberships", %{seeded: s} do
      {:ok, home} = Projects.create(:owner, %{name: "Home reports", domain: :personal})
      personal = session!(s.chief, %{project_id: home.id, domain: :personal})
      work = session!(s.pm)
      report = %{page("Private report") | url: "https://example.org/artifacts/report"}
      made!(personal, 1, @publish, %{}, report)
      made!(work, 2, @publish, %{}, %{report | title: "Work report"})
      locator = %{"url" => report.url}
      private = Turns.artifact_node(locator, :personal)
      public = Turns.artifact_node(locator, :work)
      assert private.id != public.id
      Ontic.Artifacts.Membership.record(private, work, 3)
      Ontic.Artifacts.Membership.record(public, personal, 3)

      for scope <- [{:thread, {:session, work.id}}, {:agent, s.pm}, {:project, s.triage}] do
        assert Artifacts.count(scope) == 1
        assert [%{name: "Work report", session_id: id}] = Artifacts.list(scope)
        assert id == work.id
      end

      assert [%{name: "Private report"}] = Artifacts.list({:project, home})
    end

    @tag spec: "ontic.artifacts.scopes"
    @tag spec: "ontic.artifacts.scenario.every_session"
    test "a thread lists its own, its agent lists every thread's, and the project lists both agents'",
         %{seeded: s} do
      {:ok, thread} = Threads.create(s.triage, %{title: "Poller retries"}, by: :owner)
      mine = session!(s.pm, %{thread_id: thread.id})
      other = session!(s.pm)
      theirs = session!(s.chief, %{project_id: s.triage.id})

      made!(mine, 1, @publish, %{}, page("Retry report"))
      made!(other, 2, @publish, %{}, page("Week one"))
      made!(theirs, 1, @publish, %{}, page("Chief brief"))

      assert names(Artifacts.list({:thread, {:thread, thread.id}})) == ["Retry report"]
      assert names(Artifacts.list({:thread, {:chat, s.pm.id}})) == ["Week one"]
      assert names(Artifacts.list({:agent, s.pm})) == ["Retry report", "Week one"]

      project = Projects.get_by_slug("triage")
      all = ["Chief brief", "Retry report", "Week one"]
      assert names(Artifacts.list({:project, project})) == all
      assert Artifacts.count({:project, project}) == 3

      assert [row] = Artifacts.list({:thread, {:thread, thread.id}})
      assert row.thread.name == "Poller retries"
      assert Artifacts.turn_path(row) == "/chat/#{thread.id}?turn=1&session=#{mine.id}"
    end

    @tag spec: "ontic.artifacts.scopes"
    test "a thread of a personal project on a work login lists its own page", %{seeded: s} do
      {:ok, home} = Projects.create(:owner, %{name: "Quillfeather", domain: :personal})
      session = session!(s.chief, %{project_id: home.id})
      work = session!(s.chief, %{project_id: s.triage.id})
      made!(session, 1, @publish, %{}, page("Garden plan"))
      made!(work, 1, @publish, %{}, page("Work report"))

      assert [%{name: "Garden plan", domain: :personal, thread: %{}}] =
               Artifacts.list({:thread, {:session, session.id}})

      assert Artifacts.count({:thread, {:session, session.id}}) == 1
      assert names(Artifacts.list({:thread, {:session, work.id}})) == ["Work report"]
      assert names(Artifacts.list({:agent, s.chief})) == ["Garden plan", "Work report"]
      assert names(Artifacts.list({:project, home})) == ["Garden plan"]
      assert names(Artifacts.list({:project, s.triage})) == ["Work report"]

      library = &Artifacts.library(focus: {:domain, &1}, agent: s.chief.id)
      assert names(library.(:work).rows) == ["Work report"]
      assert library.(:work).total == 1
    end

    @tag spec: "ontic.artifacts.backfill"
    test "an artifact linked before its facts were kept reads them from its URL and its turn", %{
      seeded: s
    } do
      session = session!(s.pm)
      made!(session, 4, "Artifact", %{}, "https://claude.ai/artifact/old-chart")
      [%{key: "n-" <> id}] = Artifacts.list({:agent, s.pm})

      # As Ontic stored one before: the URL alone.
      Ontic.Ontology.put_props(
        {:system, :test},
        Repo.get!(Ontic.Ontology.Node, id),
        %{"url" => "https://claude.ai/artifact/old-chart"}
      )

      assert [%{provider: "claude_artifact", external_id: "old-chart", turn_seq: 4} = row] =
               Artifacts.list({:agent, s.pm})

      assert row.session_id == session.id
      assert Artifacts.turn_path(row) =~ "?turn=4&session="
    end
  end

  describe "search" do
    @tag spec: "ontic.artifacts.search"
    test "every word must match the title, place, summary or thread, within one provider" do
      rows = [
        %{
          name: "Poller report",
          provider: "exoterm",
          url: "https://exoterm.dev/artifacts/1",
          summary: "Retries by hour",
          thread: %{name: "Support triage"}
        },
        %{name: "Layout", provider: "widget", thread: nil},
        %{name: "poller.html", provider: "file", path: "/x/poller.html", thread: nil}
      ]

      found = &(rows |> Artifacts.filter(&1, &2) |> Enum.map(fn row -> row.name end))

      assert found.("", "all") == ["Poller report", "Layout", "poller.html"]
      assert found.("POLLER", "all") == ["Poller report", "poller.html"]
      assert found.("hour triage", "all") == ["Poller report"]
      assert found.("poller", "files") == ["poller.html"]
      assert found.("", "widgets") == ["Layout"]
      assert found.("", "codex") == []
    end
  end

  describe "previews" do
    setup do
      Ontic.TestEnv.put(Exoterm, reader: Reader)
      %{dir: Ontic.TestTmp.dir!("previews")}
    end

    defp none(_session, _id), do: nil

    @tag spec: "ontic.artifacts.exoterm_preview"
    test "an Exoterm page reads through its reader, and a refusal keeps its words" do
      row = %{provider: "exoterm", external_id: "a-1"}

      assert {:ok, %{kind: :markdown, source: "# Page a-1", version: 3}} =
               Artifacts.preview(row, &none/2)

      assert {:error, "Exoterm has no such page for you."} =
               Artifacts.preview(%{row | external_id: "gone"}, &none/2)
    end

    @tag spec: "ontic.artifacts.file_preview"
    test "a file shows its own text, never one that may hold credentials", %{dir: dir} do
      html = Path.join(dir, "poller.html")
      File.write!(html, "<h1>Poller</h1>")
      File.mkdir_p!(Path.join(dir, ".ssh"))
      secret = Path.join(dir, ".ssh/keys.html")
      File.write!(secret, "key")
      linked = Path.join(dir, "linked.html")
      File.ln_s!(secret, linked)

      file = &Artifacts.preview(%{provider: "file", path: &1}, fn _, _ -> nil end)
      assert {:ok, %{kind: :html, source: "<h1>Poller</h1>"}} = file.(html)
      assert {:error, "This file may hold credentials" <> _} = file.(secret)
      assert {:error, "This file may hold credentials" <> _} = file.(linked)
      assert {:error, "This file is no longer" <> _} = file.(Path.join(dir, "gone.html"))
    end

    # Real Pillow-encoded, decodable raster image fixtures:
    # 2x2 RGBA PNG, 4x3 baseline & progressive JPEG, 3x2 2-frame animated GIF,
    # 6x5 2-frame animated WebP (VP8X/ANIM/ANMF), 5x4 lossless WebP (VP8L), 7x3 lossy WebP (VP8).
    @png Base.decode64!(
           "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP8z8Dwn4GBgYEJRIAwAB8XAgICR7MUAAAAAElFTkSuQmCC"
         )
    @jpg Base.decode64!(
           "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAUDBAQEAwUEBAQFBQUGBwwIBwcHBw8LCwkMEQ8SEhEPERETFhwXExQaFRERGCEYGh0dHx8fExciJCIeJBweHx7/2wBDAQUFBQcGBw4ICA4eFBEUHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh7/wAARCAADAAQDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDmaKKK/og/CT//2Q=="
         )
    @jpg_progressive Base.decode64!(
                       "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAUDBAQEAwUEBAQFBQUGBwwIBwcHBw8LCwkMEQ8SEhEPERETFhwXExQaFRERGCEYGh0dHx8fExciJCIeJBweHx7/2wBDAQUFBQcGBw4ICA4eFBEUHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh7/wgARCAADAAQDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAVAQEBAAAAAAAAAAAAAAAAAAAGB//aAAwDAQACEAMQAAABmCiBP//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAQUCf//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQMBAT8Bf//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQIBAT8Bf//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEABj8Cf//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAT8hf//aAAwDAQACAAMAAAAQA//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQMBAT8Qf//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQIBAT8Qf//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAT8Qf//Z"
                     )
    @gif Base.decode64!(
           "R0lGODlhAwACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAwACAAAIBgABCBwYEAAh+QQBCgABACwAAAAAAwACAIEAAP8AAAAAAAAAAAAIBgABCBwYEAA7"
         )
    @webp_anim Base.decode64!(
                 "UklGRsoAAABXRUJQVlA4WAoAAAACAAAABQAABAAAQU5JTQYAAAAAAAAAAABBTk1GSgAAAAAAAAAAAAUAAAQAAGQAAAJWUDggMgAAADABAJ0BKgYABQABQCYloAADcAD+8ut///mwP/bz/wR6Af//0uD//pcH//S4P/SkAAAAQU5NRkwAAAAAAAAAAAAFAAAEAABkAAAAVlA4IDQAAAA0AQCdASoGAAUAAAAmJaAAA3AA/ukiH//3nz//ufP/+58/6M///yn7//I4//8jj/5QIAAA"
               )
    @webp_lossless Base.decode64!("UklGRhwAAABXRUJQVlA4TBAAAAAvBMAAAAdQ5ChZ/wMR0f8A")
    @webp_lossy Base.decode64!(
                  "UklGRi4AAABXRUJQVlA4ICIAAABwAQCdASoHAAMAAUAmJZQCdAFAAAD+/DeBV/fU6D4r4AAA"
                )

    @tag spec: "ontic.artifacts.file_preview"
    @tag spec: "ontic.artifacts.backfill"
    test "a local raster image classifies under files and previews via /files/artifacts/:id", %{
      dir: dir
    } do
      cases = [
        {"shot.png", @png, 2, 2},
        {"SHOT.PNG", @png, 2, 2},
        {"photo.jpg", @jpg, 4, 3},
        {"photo.jpeg", @jpg_progressive, 4, 3},
        {"anim.gif", @gif, 3, 2},
        {"anim.webp", @webp_anim, 6, 5},
        {"lossless.webp", @webp_lossless, 5, 4},
        {"lossy.webp", @webp_lossy, 7, 3}
      ]

      for {name, bytes, width, height} <- cases do
        path = Path.join(dir, name)
        File.write!(path, bytes)
        node_id = Ecto.UUID.generate()

        digest =
          :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> String.slice(0, 12)

        assert %{provider: "file", content_type: "image"} =
                 facts = Artifacts.facts(%{"path" => path})

        row = Map.merge(facts, %{key: "n-" <> node_id, name: name, thread: nil})
        assert [%{name: ^name}] = Artifacts.filter([row], "", "files")

        expected_src = "/files/artifacts/#{node_id}?v=#{digest}"

        assert {:ok,
                %{
                  kind: :image,
                  src: ^expected_src,
                  width: ^width,
                  height: ^height,
                  local?: false
                } = preview} = Artifacts.preview(row, &none/2)

        refute String.starts_with?(preview.src, "data:")
        refute Map.has_key?(preview, :bytes)
        refute Map.has_key?(preview, :mime)
      end

      # A row without an artifact node id never invents a route.
      png_path = Path.join(dir, "shot.png")

      assert {:ok, %{kind: :none}} =
               Artifacts.preview(%{provider: "file", path: png_path}, &none/2)
    end

    @tag spec: "ontic.artifacts.part_preview"
    test "a widget published from a later session previews the published page", %{seeded: s} do
      file = "/x/#{Ecto.UUID.generate()}/r.html"
      source = %{path: file, sha256: "s"}
      input = %{"kind" => "html", "spec" => %{"title" => "Layout"}}
      shown = %{part_ref: "p-" <> Ecto.UUID.generate(), source: source}
      made!(session!(s.pm), 1, "mcp__ontic__thread_show_part", input, shown)
      made!(session!(s.pm), 1, @publish, %{"file_path" => file}, page("Layout"))

      assert [%{provider: "exoterm", external_id: id} = row] = Artifacts.list({:agent, s.pm})
      text = "# Page #{id}"
      assert {:ok, %{kind: :markdown, source: ^text}} = Artifacts.preview(row, &none/2)

      # One stored before still holds the widget's call.
      stale = Map.merge(row, %{part_ref: "p-1", call_id: "c-1"})
      assert {:ok, %{source: ^text}} = Artifacts.preview(stale, &none/2)
    end

    @tag spec: "ontic.artifacts.part_preview"
    test "a widget whose call Antigravity emptied is drawn from its file", ctx do
      session = emptied!(ctx, "call-1")
      file = Path.join(ctx.dir, "layout.html")
      html = "<p style='color: var(--o-ink)'>Two columns</p>"
      File.write!(file, html)
      sha = Base.encode16(:crypto.hash(:sha256, html), case: :lower)

      row = %{
        provider: "widget",
        name: "Layout",
        part_ref: "p-1",
        call_id: "call-1",
        session_id: session.id,
        source: %{"path" => file, "sha256" => sha}
      }

      # The store itself: these tests run their sessions on a harness of their own.
      stored = fn session, id -> AgyStore.call(session.pointer, id) end
      read = &Artifacts.preview(&1, stored)
      assert %{call_id: "call-1", input: input} = stored.(session, "call-1")
      assert input == %{}

      assert {:ok, %{kind: :part, entry: entry}} = read.(row)
      assert {:ok, %{html: ^html, title: "Layout", inherit_theme: true}} = entry.validation
      # Read again from its input, as for a tile or a linked machine, it is the same widget.
      assert PartComponents.validate(entry) == entry.validation
      refute shown(entry) =~ "File changed since"

      File.write!(file, "<p>Three columns</p>")
      assert {:ok, %{entry: entry}} = read.(row)
      assert {:ok, %{html: "<p>Three columns</p>", inherit_theme: false}} = entry.validation
      assert shown(entry) =~ "File changed since"

      File.rm!(file)
      assert {:error, words} = read.(row)
      assert words =~ "Antigravity no longer keeps what this was drawn from"
      assert words =~ file

      lost = {:error, "Antigravity no longer keeps what this was drawn from."}
      assert read.(Map.delete(row, :source)) == lost
      assert read.(%{row | provider: "chart"}) == lost

      closed = Path.join(ctx.dir, ".ssh/keys.html")
      File.mkdir_p!(Path.dirname(closed))
      File.write!(closed, "key")
      assert {:error, "This file may hold" <> _} = read.(put_in(row, [:source, "path"], closed))
    end

    @tag spec: ["ontic.artifacts.part_preview", "ontic.artifacts.kept_inputs"]
    test "a part whose call Antigravity emptied is drawn from what Ontic kept", ctx do
      session = emptied!(ctx, "call-1")
      tool = "mcp__ontic__thread_show_part"
      stored = fn session, id -> AgyStore.call(session.pointer, id) end
      emptied = fn _session, _id -> %{input: %{}} end
      ref = &"p-#{&1}-#{System.unique_integer([:positive])}"

      widget = %{
        "kind" => "html",
        "spec" => %{"title" => "Layout", "html" => "<p>Two</p>", "height" => 200}
      }

      chart = %{
        "kind" => "chart",
        "spec" => %{
          "mark" => "bar",
          "title" => "Retries",
          "data" => %{"values" => [%{"day" => "Mon", "n" => 3}]},
          "encoding" => %{
            "x" => %{"field" => "day", "type" => "nominal"},
            "y" => %{"field" => "n", "type" => "quantitative"}
          }
        }
      }

      made!(session, 1, tool, widget, %{part_ref: ref.("w")})
      made!(session, 1, tool, chart, %{part_ref: ref.("c")})
      rows = Map.new(Artifacts.list({:thread, {:session, session.id}}), &{&1.name, &1})

      for {name, input} <- [{"Layout", widget}, {"Retries", chart}] do
        %{call_id: call_id} = row = rows[name]
        eventually(fn -> KeptInputs.read(session.id, call_id) end)
        assert {:ok, %{kind: :part, entry: %{input: ^input}}} = Artifacts.preview(row, emptied)
      end

      # A widget's file is read as ever, and what the call said of it is kept.
      file = Path.join(ctx.dir, "wide.html")
      File.write!(file, "<p>Wide</p>")
      input = %{"kind" => "html", "spec" => %{"title" => "Wide", "path" => file, "height" => 640}}
      keep!(session, "call-1", input, stored)
      source = %{"path" => file, "sha256" => "another"}
      row = Map.merge(rows["Layout"], %{call_id: "call-1", source: source})
      assert {:ok, %{entry: entry}} = Artifacts.preview(row, stored)
      assert {:ok, %{height: 640, html: "<p>Wide</p>", title: "Wide"}} = entry.validation
      assert shown(entry) =~ "File changed since"

      File.rm!(file)
      assert {:error, words} = Artifacts.preview(row, stored)
      assert words =~ file
    end

    @tag spec: "ontic.artifacts.kept_inputs"
    test "an input is kept whole and for the owner alone, or not at all", %{seeded: s} do
      Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)
      session = session!(s.pm)
      input = &%{"kind" => "html", "spec" => %{"title" => "Layout", "html" => &1}}

      # The live session keeps 64 KB of a text, and the program's store has all of it.
      whole = input.(String.duplicate("<p>row</p>", 10_000))
      cut = input.(binary_part(whole["spec"]["html"], 0, 64 * 1024))

      keep!(session, "c-cut", cut, fn %{id: id}, "c-cut" when id == session.id ->
        %{input: whole}
      end)

      assert KeptInputs.read(session.id, "c-cut") == whole

      dir = Ontic.Paths.part_inputs_dir(session.id)
      assert [file] = File.ls!(dir)
      assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
      assert Bitwise.band(File.stat!(Path.join(dir, file)).mode, 0o777) == 0o600

      log =
        capture_log(fn ->
          keep!(session, "c-gone", cut, &none/2)
          keep!(session, "c-token", input.("<p>ghp_abc</p>"), &none/2)
          large = input.(String.duplicate("a", 600_000))
          keep!(session, "c-large", cut, fn _, _ -> %{input: large} end)
        end)

      for {id, why} <- [
            {"c-gone", "its call can't be read"},
            {"c-token", "it may hold a secret"},
            {"c-large", "it is over 512 KB"}
          ] do
        assert KeptInputs.read(session.id, id) == nil
        assert log =~ "#{id} in #{session.id} is not kept: #{why}"
      end

      refute log =~ "ghp_"
    end

    defp keep!(session, call_id, input, stored_call) do
      {:ok, pid} = KeptInputs.keep(session, call_id, input, stored_call)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
      assert reason in [:normal, :noproc]
    end

    # As the pane draws it.
    defp shown(entry) do
      OnticWeb.WidgetController.bind_session(%{"live_socket_id" => "previews"})
      context = %{scope: :artifact_preview, owner: nil, domain: :work}
      entry = Map.merge(entry, %{id: "artifact-1", mode: "chart", widget_context: context})
      render_component(&PartComponents.part/1, entry: entry, reader: true)
    end

    # A session whose store holds the step of `call_id` as Antigravity leaves an old one: its id
    # and its name, without arguments.
    defp emptied!(%{seeded: s, dir: dir}, call_id) do
      id = "agy-emptied"
      file = AgyStore.path(dir, id)
      File.mkdir_p!(Path.dirname(file))
      call = field(1, call_id) <> field(2, "call_mcp_tool")
      step = Base.encode16(field(5, field(4, call)))

      sql = """
      CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, step_payload BLOB, error_details BLOB);
      INSERT INTO steps VALUES (0, 132, 3, X'#{step}', NULL);
      """

      {_, 0} = System.cmd("sqlite3", [file, sql])

      session!(s.pm, %{
        harness: :antigravity,
        harness_session_id: id,
        pointer: %{"harness" => "antigravity", "home" => dir, "id" => id}
      })
    end

    defp field(number, value), do: <<number * 8 + 2, byte_size(value)>> <> value
  end
end
