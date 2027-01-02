defmodule OnticWeb.ThreadComponentsTest do
  # Thread layout C's lane (docs/design/STYLE.md, Threads and prose): one
  # text edge with the agent's mark hung outside it, the bubble at the prose
  # size, and the rhythm between entries read from the gap tokens.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias OnticWeb.{HookSource, ThreadComponents}

  @node System.find_executable("node")
  @thread %{name: "Diagnose", mark: %{shape: 2, hue: 3, dup: false}}
  @at ~U[2026-12-07 06:26:34Z]

  setup do: Ontic.TestEnv.mark_async()

  @tag spec: "ontic.web.threads.req.remote_thread"
  test "Fast on a linked thread waits for the other machine" do
    switch = %{
      label: "GPT-6.3 Astra",
      logins: [],
      models: [],
      others: [],
      effort: nil,
      default_effort: nil,
      efforts: [],
      tier: nil,
      tiers: [%{id: "fast", name: "Fast"}]
    }

    doc =
      render_component(&ThreadComponents.remote_switch/1,
        runs: %{harness: :codex},
        switch: switch
      )
      |> LazyHTML.from_fragment()

    selector = "#composer-fast[data-no-optimistic][aria-pressed=false]"
    assert Enum.count(LazyHTML.query(doc, selector)) == 1
    # An older Ontic there says nothing of Daybreak.
    assert Enum.empty?(LazyHTML.query(doc, "#composer-daybreak"))
  end

  @tag spec: "ontic.web.threads.req.permission_toggle"
  test "Run free waits for the server in both directions" do
    for {mode, checked, next} <- [{:ask, false, "run_free"}, {:run_free, true, "ask"}] do
      doc =
        render_component(&ThreadComponents.permission_toggle/1,
          id: "permission",
          thread: %{version: %{permission: :ask}},
          mode: mode
        )
        |> LazyHTML.from_fragment()

      selector = "#permission[role=switch][data-no-optimistic][aria-checked=#{checked}]"
      assert Enum.count(LazyHTML.query(doc, selector <> "[phx-value-permission=#{next}]")) == 1
    end
  end

  @tag spec: "ontic.web.threads.req.evidence_fold"
  test "a work thread cannot read personal uploads, remote paths or out-of-root paths" do
    state = Ontic.TestTmp.dir!("project-uploads")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))
    project = %{slug: "work", domain: :work, space_id: nil, workdir: state}

    local = %{
      remote: nil,
      thread: %{project: project},
      domain_focus: :work,
      links: nil,
      facts: %{},
      tickets: %{}
    }

    own = Path.join(Ontic.Paths.uploads_dir("work"), "notes.md")
    other = Path.join(Ontic.Paths.uploads_dir("personal"), "notes.md")
    assert %{path: ^own} = OnticWeb.EvidenceSource.preview(local, %{ref: own})
    refute OnticWeb.EvidenceSource.preview(local, %{ref: other})
    refute OnticWeb.EvidenceSource.preview(%{local | domain_focus: :all}, %{ref: other})

    remote = %{local | remote: %{instance: "peer"}}
    refute OnticWeb.EvidenceSource.preview(remote, %{ref: "lib/app.ex:45", what: "Entry"})

    refs = ~w[/repo2/file.ex ../secret.ex .env.local javascript:alert(1) https:///foo]
    items = for ref <- refs, do: %{ref: ref, what: "Ref"}
    assert {[], copies} = OnticWeb.EvidenceSource.rows(items, local)
    assert Enum.map(copies, & &1.ref) == refs

    File.mkdir_p!(Path.dirname(own))
    File.mkdir_p!(Path.dirname(other))
    File.write!(other, "personal")
    File.ln_s!(other, own)

    assert {:error, "Preview unavailable."} =
             OnticWeb.EvidenceSource.excerpt(%{path: own, from: 1}, project)
  end

  @tag spec: "ontic.web.threads.req.council_reader"
  test "twenty members scroll separately from the selected answer" do
    members =
      for seat <- 1..20 do
        %{
          id: "seat-#{seat}",
          role: "Reviewer #{seat}",
          harness: :codex,
          model: "gpt-5",
          effort: nil,
          profile: "team",
          domain: :work
        }
      end

    council = %{topic: "Review", members: members, member: List.last(members)}

    doc =
      (&ThreadComponents.council_drawer/1)
      |> render_component(council: council, close: "/chat", answer: %{text: "Ready", parts: []})
      |> LazyHTML.from_fragment()

    selector = "#council-members.max-h-32.overflow-y-auto"
    assert Enum.count(LazyHTML.query(doc, selector <> " [role=radio]")) == 20
    assert Enum.count(LazyHTML.query(doc, "#council-members-seat-20[aria-checked=true]")) == 1

    assert Enum.count(
             LazyHTML.query(doc, "#council-drawer-body.overflow-y-auto #council-answer-seat-20")
           ) == 1
  end

  @tag spec: ["ontic.web.shell.req.usage_pace", "ontic.web.threads.req.composer_quota"]
  test "primary rings ignore blocked third-party weeks and an idle inner ring has no arc" do
    idle = %{window: "5h", limit: "default", state: :inactive, used: 0, elapsed: 40}
    week = %{window: "7d", limit: "default", state: :ok, used: 26, elapsed: 40}
    blocked_3p = Map.merge(week, %{state: :blocked, used: 100, limit: "Third-party"})

    antigravity = %{
      harness: :antigravity,
      profile: "personal",
      windows: [idle, week],
      extra: [blocked_3p]
    }

    blocked_default = %{
      harness: :claude,
      profile: "work",
      windows: [%{window: "7d", limit: "default", state: :blocked, used: 100, elapsed: 40}],
      extra: []
    }

    doc =
      (&OnticWeb.UsageStrip.render/1)
      |> render_component(
        id: "toolbar-rings",
        placement: :thread,
        current: false,
        active: nil,
        linked: nil,
        machine: nil,
        cap?: false,
        profiles: [antigravity, blocked_default]
      )
      |> LazyHTML.from_fragment()

    assert Enum.count(
             LazyHTML.query(doc, "#toolbar-rings.overflow-y-auto.scrollbar-hidden button")
           ) == 2

    agy_ring = LazyHTML.query(doc, "#toolbar-ring-antigravity-cGVyc29uYWw")

    assert Enum.count(LazyHTML.query(agy_ring, "[data-window='7d'][data-level=room] path")) == 1
    assert Enum.empty?(LazyHTML.query(agy_ring, "[data-level=used_up]"))
    assert Enum.empty?(LazyHTML.query(agy_ring, ".text-stuck-ink"))
    assert Enum.count(LazyHTML.query(agy_ring, "[data-level=idle] circle[stroke-dasharray]")) == 1
    assert Enum.empty?(LazyHTML.query(agy_ring, "[data-level=idle] path"))

    claude_ring = LazyHTML.query(doc, "#toolbar-ring-claude-d29yaw")

    # Used up is one arc round the whole ring, open where the clock stands.
    assert Enum.count(LazyHTML.query(claude_ring, "path.text-stuck-ink")) == 1
    assert Enum.empty?(LazyHTML.query(claude_ring, "circle.text-stuck-ink"))
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "a used-up ring is open at the share of the window gone, also at noon, and whole without one" do
    ring = fn elapsed ->
      week = %{window: "7d", limit: "default", state: :blocked, used: 100, elapsed: elapsed}
      profile = %{harness: :antigravity, profile: "default", windows: [week], extra: []}

      (&OnticWeb.Inspector.rings/1)
      |> render_component(profiles: [profile])
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-level=used_up]")
    end

    # Where the arc starts and ends, around the ring's center.
    ends = fn elapsed ->
      assert [d] =
               ring.(elapsed) |> LazyHTML.query("path.text-stuck-ink") |> LazyHTML.attribute("d")

      assert ["M" <> x1, y1, _r, _ry, "0", "1", "1", x2, y2] = String.split(d)
      for n <- [x1, y1, x2, y2], do: String.to_float(n) - 50
    end

    # Halfway the gap is at the bottom: the arc starts left of it and ends right of it.
    assert [x1, y1, x2, y2] = ends.(50)
    assert x1 < 0 and x2 > 0 and y1 > 40 and y2 > 40

    # A window that just began or is about to end has its gap across noon.
    for elapsed <- [0, 100] do
      assert [x1, y1, x2, y2] = ends.(elapsed)
      assert x1 > 0 and x2 < 0 and y1 < -40 and y2 < -40
    end

    whole = ring.(nil)
    assert Enum.empty?(LazyHTML.query(whole, "path"))
    assert Enum.count(LazyHTML.query(whole, "circle.text-stuck-ink")) == 1
  end

  test "Thoughts starts on the text edge and is a small row on the desk" do
    thought = doc(%{id: "th", type: :thought, live?: false, text: "Looking.", at: @at})
    [class] = thought |> LazyHTML.query("#th-toggle") |> LazyHTML.attribute("class")

    # The pull is the button's own padding.
    assert class =~ "px-2.5" and class =~ "-ml-2.5"
    assert class =~ "desk:min-h-(--o-control-sm)" and class =~ "max-desk:min-h-(--o-hit)"
  end

  defp doc(entry) do
    (&ThreadComponents.entry/1)
    |> render_component(entry: entry, thread: @thread)
    |> LazyHTML.from_fragment()
  end

  @tag spec: [
         "ontic.web.threads.req.composer_keys_and_draft",
         "ontic.web.threads.req.side_chat",
         "ontic.web.threads.req.typing_off_layout"
       ]
  test "both composers reserve Enter for composition, Alt, and unmodified phone input, and never measure layout" do
    for name <- [".Composer", ".CompactComposer"] do
      hook = HookSource.read!("lib/ontic_web/components/thread_components.ex", name)

      assert hook =~
               ~s|const phoneKeys = () => document.documentElement.hasAttribute("data-phone-keys")|

      normalized = String.replace(hook, ~r/\n +/, "\n")
      assert normalized =~ "if (e.isComposing || e.keyCode === 229) return\n"
      assert normalized =~ "if (e.key !== \"Enter\" || e.altKey) return\n"

      assert normalized =~
               "if (!e.metaKey && !e.ctrlKey && (e.shiftKey || phoneKeys())) return\ne.preventDefault()\n" or
               (normalized =~ "const mod = e.metaKey || e.ctrlKey\n" and
                  normalized =~
                    "if (!mod && (e.shiftKey || phoneKeys())) return\ne.preventDefault()\n")
    end

    typing = HookSource.read!("lib/ontic_web/components/thread_components.ex", ".Composer")
    assert typing =~ "grow() { this.grower.dataset.value = this.input.value }"

    refute typing =~
             ~r/scrollHeight|offsetHeight|clientHeight|getBoundingClientRect|getComputedStyle|style\.height/
  end

  @tag spec: ["ontic.web.threads.req.call_detail", "ontic.web.threads.req.image_attachments"]
  test "short output stays whole, escaped previews end on an entity boundary, and image lightboxes use selector-safe ids" do
    summarize = fn output, words ->
      ThreadComponents.summarize_output(%{output: output, status: :completed}, words)
    end

    refute summarize.("ok\n", %{shell?: true}).truncated?
    refute summarize.("1→example\n", %{tool: "Read"}).truncated?
    assert summarize.(String.duplicate("ok\n", 13), %{shell?: true}).truncated?

    output = "a" <> String.duplicate("<", 64 * 1024)
    assert {:safe, preview} = summarize.(output, %{}).preview
    assert byte_size(preview) <= 64 * 1024
    assert String.ends_with?(preview, "&lt;")

    image = %{id: "test-image", name: "Test image", mime: "image/png", width: 1, height: 1}

    ids =
      for id <- ["prompt:1", "prompt-1"] do
        html =
          (&ThreadComponents.image_list/1)
          |> render_component(id: id, images: [image])
          |> LazyHTML.from_fragment()

        [dialog_id] = html |> LazyHTML.query("[role=dialog]") |> LazyHTML.attribute("id")
        assert dialog_id =~ ~r/\A[A-Za-z][A-Za-z0-9_-]*\z/
        dialog_id
      end

    assert Enum.uniq(ids) == ids

    multi = [
      %{id: "img-a", name: "First.png", mime: "image/png", width: 320, height: 200},
      %{id: "img-b", name: "Second.png", mime: "image/png", width: 320, height: 200},
      %{id: "img-c", name: "Third.png", mime: "image/png", width: 320, height: 200}
    ]

    gallery =
      (&ThreadComponents.image_list/1)
      |> render_component(id: "msg-multi", images: multi)
      |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(gallery, "[data-image-gallery]")) == 1
    assert Enum.count(LazyHTML.query(gallery, "button[data-lightbox-open]")) == 3

    places =
      gallery
      |> LazyHTML.query("[id$='-place']")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

    assert places == ["1 / 3", "2 / 3", "3 / 3"]
    assert Enum.count(LazyHTML.query(gallery, "[id$='-nav'][hidden]")) == 0
    assert Enum.count(LazyHTML.query(gallery, "[id$='-prev'][disabled]")) == 1
    assert Enum.count(LazyHTML.query(gallery, "[id$='-next'][disabled]")) == 1
    assert Enum.count(LazyHTML.query(gallery, "[role=dialog].overscroll-x-contain")) == 3

    single =
      (&ThreadComponents.image_list/1)
      |> render_component(id: "msg-one", images: [image])
      |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(single, "[id$='-nav'][hidden]")) == 1

    gallery_js = File.read!("assets/js/image_gallery.js")
    assert gallery_js =~ ~r/addEventListener\(\s*"gesturestart"/
    assert gallery_js =~ ~r/addEventListener\(\s*"touchmove"/
    assert gallery_js =~ ~s|"wheel"|
    assert gallery_js =~ ~s|"pointerdown"|
    assert gallery_js =~ ~s|"ArrowLeft"|
    assert gallery_js =~ ~s|"ArrowRight"|

    panel_js = File.read!("assets/js/panel_swipe.js")
    assert panel_js =~ ~s|"pointerdown"|
    assert panel_js =~ ~s|hitText|
    assert panel_js =~ ~s|.o-panel-bar|
  end

  @tag spec: "ontic.web.threads.req.image_attachments"
  @tag skip: is_nil(@node) && "needs node"
  test "image gallery handles slow pinch, trackpad accumulation, wheel axis lock and pan listener cleanup" do
    {out, status} =
      System.cmd(@node, ["--test", "test/browser/image_gallery.mjs"], stderr_to_stdout: true)

    assert status == 0, out
  end

  @tag spec: ["ontic.web.threads.req.thread_lane", "ontic.web.threads.req.paced_page"]
  test "entries share one text edge, hang marks on desk, and keep open details while streaming" do
    agent =
      doc(%{
        id: "msg-1",
        type: :agent,
        text: "The cause, in words.",
        head?: true,
        reply?: true,
        at: @at
      })

    [article] = agent |> LazyHTML.query("article[data-entry=agent][data-head]") |> Enum.to_list()
    refute article |> LazyHTML.attribute("class") |> hd() =~ "pl-"
    head = LazyHTML.query(article, "#msg-1-head")
    assert head |> LazyHTML.query("span.hang\\:block svg") |> Enum.count() == 1
    assert head |> LazyHTML.query("span.hang\\:hidden svg") |> Enum.count() == 1
    assert head |> LazyHTML.attribute("class") |> hd() =~ "mb-(--o-gap-head-after)"
    assert LazyHTML.text(head) =~ "Diagnose"
    assert article |> LazyHTML.query(".md-prose") |> LazyHTML.text() =~ "The cause, in words."

    you = doc(%{id: "you-1", type: :you, text: "Why did it fail?", queued: false, at: @at})
    [bubble, time] = you |> LazyHTML.query("[data-entry=you] > p") |> Enum.to_list()
    assert LazyHTML.text(time) =~ ~r/\d:\d\d\x{A0}[AP]M/u
    assert bubble |> LazyHTML.attribute("class") |> hd() =~ "text-prose"

    streaming =
      (&ThreadComponents.message_text/1)
      |> render_component(id: "msg-1", text: "One.\n\nTwo.", streaming: true)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#msg-1-text")

    assert streaming |> LazyHTML.attribute("phx-hook") == ["OnticWeb.ThreadComponents.KeepOpen"]
  end

  describe "subagents" do
    defp subagent(id, status, extra \\ %{}) do
      Map.merge(
        %{
          work_id: id,
          name: "Read the sources",
          agent_type: "Explore",
          call_id: "c-" <> id,
          background?: true,
          status: status,
          last_action: nil,
          tool_uses: nil,
          tokens: nil,
          duration_ms: nil,
          summary: nil,
          started_at: @at,
          ended_at: nil
        },
        extra
      )
    end

    @tag spec: "ontic.web.threads.req.subagent_strip"
    test "the strip draws one row per running subagent, with what it does in words and no tool's wire name" do
      assert render_component(&ThreadComponents.subagent_strip/1, subagents: []) == ""

      item =
        subagent("w1", :running, %{
          last_action: "mcp__slack__slack_search_messages",
          tool_uses: 3,
          tokens: 17_187
        })

      html =
        render_component(&ThreadComponents.subagent_strip/1,
          subagents: [item, subagent("w2", :running, %{name: nil, agent_type: nil})]
        )

      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.attribute(doc["#subagent-strip"], "role") == ["status"]
      assert LazyHTML.attribute(doc["#subagent-strip"], "class") |> hd() =~ "offline:hidden"

      assert LazyHTML.attribute(doc["#subagent-strip .o-row"], "id") == [
               "subagent-w1",
               "subagent-w2"
             ]

      row = doc["#subagent-w1"] |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
      assert row =~ "Read the sources"
      assert row =~ "3 tools"
      assert row =~ "17k tokens"
      refute row =~ "mcp__"
      assert doc["#subagent-w1 .o-live-dot"] |> Enum.count() == 1
      assert doc["#subagent-w1-clock"] |> Enum.count() == 1
      assert doc["#subagent-w2"] |> LazyHTML.text() =~ "Subagent"
    end

    defp call(id, name, input) do
      name
      |> Ontic.Activity.call(input)
      |> Map.merge(%{
        call_id: id,
        name: name,
        status: :completed,
        owner?: false,
        started_at: @at,
        ended_at: @at
      })
    end

    @tag spec: "ontic.web.threads.req.subagent_evidence"
    test "the evidence row counts subagents, and the drawer lists each with its state in words" do
      assert ThreadComponents.evidence_label(%{refs: 2, commands: 3, facts: 1, subagents: 1}) ==
               "Evidence · 2 refs · 1 subagent · 3 commands · 1 fact"

      assert ThreadComponents.evidence_label(%{refs: 0, commands: 0, facts: 0, subagents: 2}) ==
               "Evidence · 2 subagents"

      run = %{
        id: "run-c-a",
        type: :run,
        at: @at,
        since: @at,
        evidence: [],
        calls: [
          call("c-w1", "Agent", %{"description" => "Read the sources"}),
          call("c-9", "Bash", %{"command" => "mix test"})
        ],
        subagents: [
          subagent("w1", :completed, %{
            summary: "Three sources read.",
            duration_ms: 42_000,
            tool_uses: 1,
            tokens: 9_400
          }),
          subagent("w2", :running),
          subagent("w3", :failed),
          subagent("w4", :stopped)
        ]
      }

      html =
        render_component(&ThreadComponents.evidence_drawer/1,
          run: run,
          thread: @thread,
          href: fn id -> "/t?call=" <> id end,
          back: "/t?evidence=run-c-a",
          close: "/t"
        )

      doc = LazyHTML.from_fragment(html)
      assert doc["#evidence-subagents h3"] |> LazyHTML.text() =~ "Subagents · 4"

      words =
        for id <- ~w(w1 w2 w3 w4) do
          doc["#evidence-subagent-#{id} [data-lamp]"] |> LazyHTML.text() |> String.trim()
        end

      assert words == ["Done", "Running", "Failed", "Stopped"]

      assert LazyHTML.attribute(doc["#evidence-subagent-w3 [data-lamp]"], "data-lamp") == [
               "stuck"
             ]

      done = doc["#evidence-subagent-w1"] |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
      assert done =~ "Explore · 42s · 1 tool · 9.4k tokens"
      assert done =~ "Three sources read."
      assert doc["#evidence-subagent-w2-clock"] |> Enum.count() == 1

      # The Agent call that started w1 is listed as w1, not again under Work.
      refute doc["#evidence-work"] |> LazyHTML.text() =~ "Read the sources"
      assert doc["#evidence-work"] |> Enum.count() == 1
    end

    @tag spec: "ontic.web.threads.req.subagent_model"
    test "a subagent names its model and effort on the desk in the strip and Evidence, and in its drawer on every width" do
      assert Ontic.Harness.Models.label("claude-haiku-5-5") == "Claude Haiku 5.5"
      assert Ontic.Harness.Models.label("claude-opus-4-1-20250805") == "Claude Opus 4.1"

      claude = subagent("w1", :running, %{model: "claude-haiku-5-5"})

      codex =
        subagent("w2", :completed, %{model: "gpt-6.2-sol", effort: "high", duration_ms: 9_000})

      strip =
        (&ThreadComponents.subagent_strip/1)
        |> render_component(subagents: [claude])
        |> LazyHTML.from_fragment()

      model = strip["#subagent-w1 [data-model]"]
      assert LazyHTML.text(model) == " · Haiku 5.5"
      assert LazyHTML.attribute(model, "class") == ["max-desk:hidden"]

      run = %{
        id: "run-m",
        type: :run,
        at: @at,
        since: @at,
        evidence: [],
        calls: [],
        subagents: [codex]
      }

      evidence =
        (&ThreadComponents.evidence_drawer/1)
        |> render_component(
          run: run,
          thread: @thread,
          href: fn id -> "/t?call=" <> id end,
          back: "/t?evidence=run-m",
          close: "/t"
        )
        |> LazyHTML.from_fragment()

      row = evidence["#evidence-subagent-w2"] |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
      assert row =~ "Explore · GPT-6.2 Sol, High · 9.0s"

      assert LazyHTML.attribute(evidence["#evidence-subagent-w2 [data-model]"], "class") == [
               "max-desk:hidden"
             ]

      head =
        (&ThreadComponents.subagent_parts/1)
        |> render_component(
          drawer: %{
            work_id: "w1",
            state: :loading,
            messages: [],
            truncated?: false,
            error: nil,
            meta: claude,
            parent: %{mark: :template}
          },
          close: "/t"
        )
        |> LazyHTML.from_fragment()

      assert head["#subagent-drawer-caption"] |> LazyHTML.text() =~ "Haiku 5.5"
      assert Enum.count(head["#subagent-drawer-head [data-mark]"]) == 1
    end
  end

  describe "compaction" do
    defp compaction(extra) do
      Map.merge(
        %{
          id: "compact-cb-1",
          type: :compact,
          compact_id: "cb-1",
          trigger: :auto,
          pre_tokens: 182_400,
          post_tokens: 24_000,
          summary?: true,
          at: @at
        },
        extra
      )
    end

    defp compact_doc(entry) do
      (&ThreadComponents.entry/1)
      |> render_component(entry: entry, thread: @thread, compact: &("/t?compact=" <> &1))
      |> LazyHTML.from_fragment()
    end

    @tag spec: "ontic.web.threads.req.compact_divider"
    test "a compaction with a summary is a divider whose words open the summary drawer" do
      doc = compact_doc(compaction(%{}))
      divider = doc["[data-entry=compact-divider]"]

      assert LazyHTML.attribute(divider, "role") == []
      assert LazyHTML.attribute(doc["#compact-open-cb-1"], "href") == ["/t?compact=cb-1"]

      words = doc["#compact-open-cb-1"] |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
      assert words =~ "Context compacted · 182k → 24k · "
      assert Enum.count(doc["#compact-open-cb-1 .hero-chevron-right-micro"]) == 1
    end
  end

  @tag spec: "ontic.web.shell.req.ask_about"
  test "a question from the ask window shows the question, and one line opens the rest" do
    subject = %{"about" => "pull request acme/ledger #41", "facts" => ["State: Checks failing"]}
    text = OnticWeb.AskSheet.message("Why is it red?", subject, "a1 Checks failing")
    entry = %{id: "you-1", type: :you, text: text, queued: false, at: @at}
    doc = doc(entry)

    said = fn selector -> doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim() end

    assert said.("[data-bubble]") == "Why is it red?"

    assert said.("#you-1-about-toggle") ==
             "About pull request acme/ledger #41, with what its row shows"

    assert said.("#you-1-about.hidden") =~ "listed by Ontic"
  end
end
