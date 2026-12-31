defmodule OnticWeb.MarkdownTest do
  use ExUnit.Case, async: true

  @moduletag :web_threads

  alias OnticWeb.{Markdown, UxqTurn}

  defp doc(text), do: text |> Markdown.to_html() |> LazyHTML.from_fragment()

  # The tags in order. A parser keeps them as they are only when every tag
  # opens and closes in order; it adds, closes or moves tags in malformed HTML.
  defp tags(html), do: Regex.scan(~r{</?[a-z][a-z0-9]*}, html)

  # Text outside pre and code, where raw markdown must never show.
  defp prose_text(parts) do
    parts
    |> Enum.map_join(fn
      {:html, h} -> h
      {:ref, _ref, i} -> ~s(<a data-chip="#{i}"></a>)
      {:ticket_ref, id, code?, _i} -> ticket_text(id, code?)
    end)
    |> LazyHTML.from_fragment()
    |> LazyHTML.to_tree()
    |> texts()
  end

  @tag spec: "ontic.web.shell.req.ink"
  test "a link to a part of a page is plain words that the ink finds" do
    assert Markdown.to_html("It is red: [tests <b> failed](#a22).") =~
             ~s(red: <span class="ontic-ink-a22">tests &lt;b&gt; failed</span>.)

    assert "See [this](#about) and [that](#a1b)." |> doc() |> LazyHTML.text() =~
             "See this and that."

    refute Markdown.to_html("[this](#about)") =~ "ontic-ink"
    refute Markdown.to_html(~s(<span class="ontic-ink-a1">x</span>)) =~ ~s(<span class="ontic-ink)
  end

  @tag spec: "ontic.web.threads.req.reply_blocks"
  test "every finished prefix block matches the whole markdown render" do
    fixtures = [
      "Opening.\n\n- Run this:\n\n  ```elixir\n  one()\n\n  two()\n  ```\n\n- Check the result.\n\nClosing.",
      "Opening.\r\n\r\n- first\r\n\r\n- second\r\n\r\nClosing.",
      "Opening.\n\n- first item\n\n  a second paragraph\n\n- second item\n\nClosing.",
      "Opening.\n\n| Name | Count |\n| --- | ---: |\n| One | 1 |\n\nClosing.",
      "Read `opts[:id]`.\n\n```elixir\nMap.take(assigns, [:id, :facts])\n```\n\nClosing.",
      "Opening.\n\n~~~heex\n<div>Example</div>\n[label]: example\n~~~\n\nClosing.",
      "Opening [WIP].\n\n- [ ] Write the test.\n\nClosing."
    ]

    render = &Markdown.to_html(&1, evidence: false, id: "parity")

    for text <- fixtures do
      final = render.(text)

      for n <- 0..String.length(text) do
        {finished, tail} = text |> String.slice(0, n) |> Markdown.blocks()
        assert Enum.join(finished ++ [tail]) == String.slice(text, 0, n)

        assert String.starts_with?(final, Enum.map_join(finished, "\n", render))
      end

      {finished, tail} = Markdown.blocks(text)

      assert Enum.map(finished ++ [tail], render) |> Enum.reject(&(&1 == "")) |> Enum.join("\n") ==
               final

      if String.contains?(text, "\r") do
        assert finished == []
      else
        assert length(finished) == 2
      end
    end
  end

  defp texts(nodes) when is_list(nodes), do: Enum.map_join(nodes, &texts/1)
  defp texts({tag, _attrs, _children}) when tag in ["pre", "code"], do: ""
  defp texts({_tag, _attrs, children}), do: texts(children)
  defp texts({:comment, _}), do: ""
  defp texts(text) when is_binary(text), do: text

  @tag spec: [
         "ontic.web.threads.req.rendered_markdown",
         "ontic.web.threads.scenario.reply_renders_as_html"
       ]
  test "a reply renders headings, emphasis, lists, links, code, fences, tables and quotes" do
    d = doc(UxqTurn.reply())

    for tag <- ~w(h2 strong del ul li a code pre table blockquote),
        do: assert(LazyHTML.query(d, tag) |> Enum.count() > 0, "no <#{tag}>")

    refute LazyHTML.query(d, "h2[id]") |> Enum.any?()
    assert LazyHTML.query(d, ".md-table > table") |> Enum.count() == 1

    assert LazyHTML.query(d, "pre > code.language-json") |> LazyHTML.text() =~
             ~s("salesforce_poller")

    links = LazyHTML.query(d, "a")
    assert Enum.count(links) == 3

    for a <- links do
      assert LazyHTML.attribute(a, "target") == ["_blank"]
      assert LazyHTML.attribute(a, "rel") == ["noopener noreferrer"]
      assert [<<"https://", _::binary>>] = LazyHTML.attribute(a, "href")
    end

    for url <- [
          "https://e.test/search?q[]=a&f[x]=1",
          "https://e.test/a{b}c",
          "https://e.test/a|b",
          "https://e.test/café/日本"
        ] do
      link_doc = doc("See [the page](#{url}).")
      assert [href] = link_doc |> LazyHTML.query("a") |> LazyHTML.attribute("href"), url
      assert String.starts_with?(href, "https://e.test/"), url
    end
  end

  @tag spec: "ontic.web.threads.req.rendered_markdown"
  test "each link to the web wears one mark and keeps its address, and no other link does" do
    marks = fn text ->
      for a <- LazyHTML.query(doc(text), "a"),
          do: {LazyHTML.text(a), Enum.count(LazyHTML.query(a, ".md-url-icon"))}
    end

    assert marks.("[Orders #43](https://e.test/pull/43)") == [{"Orders #43", 1}]

    assert marks.("[**Refund** `cents`](HTTP://e.test/47 \"The refund\")") == [
             {"Refund cents", 1}
           ]

    assert marks.("https://www.e.test/a and [x](https://e.test/b)") == [{"e.test/a", 1}, {"x", 1}]
    assert marks.("| a |\n|---|\n| [x](https://e.test) |") == [{"x", 1}]
    assert marks.("[the team](mailto:team@e.test)") == [{"the team", 0}]
    assert marks.("[x](javascript:alert(1)) and [y](/settings)") == []

    a = LazyHTML.query(doc(~s{[x](https://e.test/?a=1&b="2" "Titled")}), "a")
    assert LazyHTML.attribute(a, "href") == ["https://e.test/?a=1&b=%222%22"]
    assert LazyHTML.attribute(a, "title") == ["Titled"]
  end

  @tag spec: "ontic.web.threads.req.rendered_markdown"
  test "raw HTML in agent text shows as text, and a javascript: link keeps only its words" do
    d =
      doc("""
      Look: <script>alert(1)</script> and <img src=x onerror=alert(1)>

      Then [x](javascript:alert(1)) and ![p](http://e.test/p.png)
      """)

    assert LazyHTML.query(d, "script") |> Enum.empty?()
    assert LazyHTML.query(d, "img") |> Enum.empty?()
    assert LazyHTML.text(d) =~ "<script>alert(1)</script>"
    assert LazyHTML.text(d) =~ "<img src=x onerror=alert(1)>"
    assert LazyHTML.text(d) =~ "Then x and p"
    assert LazyHTML.attribute(LazyHTML.query(d, "a"), "href") == ["http://e.test/p.png"]
  end

  @tag spec: [
         "ontic.web.threads.req.entries_and_chips",
         "ontic.web.threads.req.rendered_markdown"
       ]
  test "markers in a list item, bold text and a table cell become refs; one in code stays literal" do
    parts = Markdown.parts(UxqTurn.reply())

    assert for({:ref, ref, i} <- parts, do: {ref, i}) ==
             [{"f-3b8n1rd", 0}, {"f-7k2q9mx", 1}, {"f-5h1c3wz", 2}]

    html =
      Enum.map_join(parts, fn
        {:html, h} -> h
        _ref -> ""
      end)

    assert html =~ "<code>[[f-9p4r2qq]]</code>"
    refute prose_text(parts) =~ "[[f-"

    # A slot written by the agent is text, not a chip.
    forged = Markdown.parts(~s(<span class="ontic-chip-0"></span>))
    assert [{:html, _}] = forged
  end

  @tag spec: [
         "ontic.web.threads.req.rendered_markdown",
         "ontic.web.threads.scenario.streaming_reply_never_flips"
       ]
  test "streaming reply prefixes render without raw markdown and finish identical to stored" do
    reply = UxqTurn.reply()
    len = String.length(reply)
    cuts = Enum.uniq(Enum.to_list(1..len//17) ++ [len])

    for n <- cuts do
      parts = Markdown.parts(String.slice(reply, 0, n), open: true)

      html =
        Enum.map_join(parts, fn
          {:html, h} -> h
          {:ref, _, i} -> ~s(<a data-chip="#{i}"></a>)
          {:ticket_ref, id, code?, _i} -> ticket_text(id, code?)
        end)

      parsed = LazyHTML.from_fragment(html)
      text = parsed |> LazyHTML.to_tree() |> texts()

      assert tags(html) == parsed |> LazyHTML.to_html() |> tags(), "malformed at #{n}"

      refute text =~ "[[f-", "half marker at #{n}"
      refute text =~ "``", "backticks as text at #{n}"
      refute text =~ "**", "emphasis marks as text at #{n}"
      refute text =~ "|", "a table's pipes as text at #{n}"
    end

    assert Markdown.parts(reply, open: true) == Markdown.parts(reply)
  end

  @tag spec: [
         "ontic.web.threads.req.rendered_markdown",
         "ontic.web.threads.scenario.streaming_reply_never_flips"
       ]
  test "a streaming table shows once its whole delimiter row arrived, never its header as a paragraph" do
    intro = "Intro\n\n| Issue | Summary |"

    for prefix <- [intro, intro <> "\n", intro <> "\n| --- |", intro <> "\n| --- | --- |"] do
      html = Markdown.to_html(prefix, open: true)
      refute html =~ "|", inspect(prefix)
      refute html =~ "<table", inspect(prefix)
    end

    for prefix <- [intro <> "\n| --- | --- |\n", intro <> "\n| --- | --- |\n| 1 | 2"] do
      d = prefix |> Markdown.to_html(open: true) |> LazyHTML.from_fragment()
      assert d |> LazyHTML.query("th") |> Enum.map(&LazyHTML.text/1) == ["Issue", "Summary"]
      assert d |> LazyHTML.query("td") |> Enum.count() == 0
      refute LazyHTML.text(d) =~ "|"
    end
  end

  @tag spec: "ontic.web.threads.req.rendered_markdown"
  test "fenced code wraps line by line under a bar with its language and Copy; a long fence shows 20 lines" do
    d = doc("```json\n{\n  \"a\": {\n    \"b\": 1\n  }\n}\n```")
    assert d |> LazyHTML.query(".md-code .md-code-bar") |> LazyHTML.text() =~ "json"
    assert d |> LazyHTML.query(".md-code button[data-copy-code]") |> Enum.count() == 1
    lines = LazyHTML.query(d, "pre > code.language-json > span.l")
    assert Enum.count(lines) == 5
    assert LazyHTML.attribute(lines, "style") == ~w(--i:0 --i:2 --i:4 --i:2 --i:0)
    assert lines |> Enum.map(&LazyHTML.text/1) |> Enum.at(2) == ~s(    "b": 1)

    long = doc("```\n" <> Enum.map_join(1..31, "\n", &"line #{&1}") <> "\n```")
    assert long |> LazyHTML.query(".md-code[data-long] span.l.md-x") |> Enum.count() == 11

    assert long |> LazyHTML.query("button[data-show-all]") |> LazyHTML.text() =~
             "Show all 31 lines"

    assert doc("```\na\n```") |> LazyHTML.query("[data-show-all]") |> Enum.empty?()
  end

  @tag spec: [
         "ontic.web.threads.req.rendered_markdown",
         "ontic.web.threads.scenario.open_fence_never_shrinks"
       ]
  test "a fence still being written keeps every line and counts them so far; once closed it folds" do
    lines = Enum.map_join(1..40, "\n", &"line #{&1}")
    open = fn text -> text |> Markdown.to_html(open: true) |> LazyHTML.from_fragment() end

    for d <- [open.("Intro.\n\n```\n" <> lines <> "\n"), open.("```\n" <> lines <> "\n``")] do
      assert d |> LazyHTML.query(".md-code[data-open][data-long]") |> Enum.count() == 1
      assert d |> LazyHTML.query("span.l") |> Enum.count() == 40
      assert d |> LazyHTML.query("span.l.md-x") |> Enum.empty?()

      assert d |> LazyHTML.query("button[data-show-all]") |> LazyHTML.text() ==
               "Show all 40 lines so far"
    end

    short = open.("```\n" <> Enum.map_join(1..25, "\n", &"line #{&1}") <> "\n")
    assert short |> LazyHTML.query(".md-code[data-open]") |> Enum.count() == 1
    assert short |> LazyHTML.query("[data-show-all]") |> Enum.empty?()

    # Only the last fence is still being written; the one before it is done.
    two = open.("```\n" <> lines <> "\n```\n\n```elixir\n" <> lines <> "\n")
    assert two |> LazyHTML.query(".md-code[data-open] code.language-elixir") |> Enum.count() == 1
    assert two |> LazyHTML.query(".md-code:not([data-open]) span.l.md-x") |> Enum.count() == 20

    for d <- [open.("```\n" <> lines <> "\n```\n"), doc("```\n" <> lines <> "\n")] do
      assert d |> LazyHTML.query("[data-open]") |> Enum.empty?()
      assert d |> LazyHTML.query("span.l.md-x") |> Enum.count() == 20

      assert d |> LazyHTML.query("button[data-show-all]") |> LazyHTML.text() ==
               "Show all 40 lines"
    end
  end

  @tag spec: ["ontic.web.threads.req.rendered_markdown", "ontic.web.threads.req.phone_width"]
  test "a table carries its column count and each cell its header, short columns marked for records" do
    d = doc(UxqTurn.reply())
    assert d |> LazyHTML.query(".md-table > table.cols-7") |> Enum.count() == 1
    [first | _] = d |> LazyHTML.query(".md-table tbody tr") |> Enum.to_list()

    assert first |> LazyHTML.query("td") |> Enum.map(&LazyHTML.attribute(&1, "data-label")) ==
             [[], ["Title"], ["Owner"], ["Status"], ["Blocker"], ["Next step"], ["ETA"]]

    short =
      first |> LazyHTML.query("td[data-short]") |> Enum.map(&LazyHTML.attribute(&1, "data-label"))

    assert short == [["Owner"], ["Status"], ["ETA"]]
  end

  defp html(parts) do
    Enum.map_join(parts, fn
      {:html, h} -> h
      {:ref, _, i} -> ~s(<a data-chip="#{i}"></a>)
      {:ticket_ref, id, code?, _i} -> ticket_text(id, code?)
    end)
  end

  # A ticket id as the page draws it for a ticket no board holds.
  defp ticket_text(id, true), do: "<code>" <> id <> "</code>"
  defp ticket_text(id, false), do: id

  @tag spec: "ontic.web.threads.req.prose_references"
  test "a path reads as its file and line, its parent too when two share a name, and its sheet holds the full path and Copy" do
    text = """
    See `lib/ontic/sources.ex:66-78` and `/Users/example/dev/work/support_desk`, not `Sources.fetch/2`.

    - `lib/ontic_web/live/run_live/entries.ex:88`
    - `lib/ontic_web/live/thread_live/entries.ex:214` and `.bw/config.json`
    """

    html = text |> Markdown.parts(id: "m1") |> html()
    d = LazyHTML.from_fragment(html)
    refs = d |> LazyHTML.query("button.md-ref:not(.md-ref-id)") |> Enum.to_list()

    assert Enum.map(refs, &LazyHTML.text/1) == [
             "sources.ex:66-78",
             "support_desk",
             "run_live/entries.ex:88",
             "thread_l…/entries.ex:214",
             ".bw/config.json"
           ]

    full = [
      "lib/ontic/sources.ex:66-78",
      "/Users/example/dev/work/support_desk",
      "lib/ontic_web/live/run_live/entries.ex:88",
      "lib/ontic_web/live/thread_live/entries.ex:214",
      ".bw/config.json"
    ]

    for {ref, path} <- Enum.zip(refs, full) do
      [sheet] = LazyHTML.attribute(ref, "aria-controls")
      [click] = LazyHTML.attribute(ref, "phx-click")
      assert click =~ "#" <> sheet
      panel = LazyHTML.query(d, "#" <> sheet)
      assert panel |> LazyHTML.query("code") |> LazyHTML.text() == path
      assert panel |> LazyHTML.query("[data-copy]") |> LazyHTML.attribute("data-copy") == [path]

      assert LazyHTML.attribute(panel, "data-trigger") == [
               "#" <> hd(LazyHTML.attribute(ref, "id"))
             ]
    end

    # Each sheet sits after the block it belongs to: never inside a
    # paragraph, at the end of a list item. On the desk it follows its
    # reference.
    for sheet <- LazyHTML.query(d, ".md-sheets > section") do
      [anchor] = LazyHTML.attribute(sheet, "data-anchor")
      assert anchor == hd(LazyHTML.attribute(sheet, "data-trigger"))
      assert LazyHTML.attribute(sheet, "data-follow") == [""]
    end

    assert d |> LazyHTML.query("p .md-sheets") |> Enum.empty?()
    assert d |> LazyHTML.query("li > .md-sheets") |> Enum.count() == 2
    assert d |> LazyHTML.query("p > code") |> LazyHTML.text() == "Sources.fetch/2"
    assert tags(html) == html |> LazyHTML.from_fragment() |> LazyHTML.to_html() |> tags()
  end

  defp refs(text) do
    for ref <- text |> doc() |> LazyHTML.query("button.md-ref") do
      [sheet] = LazyHTML.attribute(ref, "aria-controls")
      full = text |> doc() |> LazyHTML.query("##{sheet} code") |> LazyHTML.text()
      {LazyHTML.text(ref), full}
    end
  end

  @tag spec: "ontic.web.threads.req.prose_references"
  test "a path in the text is a reference too, and a word with a slash is none" do
    assert refs("""
           The fault is in lib/ontic_web/live/thread_live.ex:12-14. See (./notes.md), "docs/plan.md:3"
           and lib/x.ex:12:5, then ~/reports/june and /tmp/out/report.txt.

           - test/support/other_folder/thread_live.ex: the same name
           """) == [
             {"live/thre…_live.ex:12-14", "lib/ontic_web/live/thread_live.ex:12-14"},
             {"./notes.md", "./notes.md"},
             {"docs/plan.md:3", "docs/plan.md:3"},
             {"lib/x.ex:12", "lib/x.ex:12"},
             {"~/reports/june", "~/reports/june"},
             {"/tmp/out/report.txt", "/tmp/out/report.txt"},
             {"other_folder/th…_live.ex", "test/support/other_folder/thread_live.ex"}
           ]

    for words <- [
          "and/or, 24/7, km/h. and 12/31/2026",
          "feat/new-list on origin/main in acme/payments",
          "github.com/acme/app/blob/main/lib/x.ex and www.acme.test/a.html",
          "GET /peer/v1/snapshot, /projects/forge and /api/users.json, then /ship",
          "lib/**/*.ex, $HOME/lib/x.ex, a=lib/x.ex and s3://bucket/x.csv",
          "```\nlib/x.ex\n```"
        ],
        do: assert(refs(words) == [], words)

    assert Markdown.to_html("Look at lib/x.ex. Then go on.") =~ "</button>. Then go on."
  end

  @tag spec: "ontic.web.threads.req.prose_references"
  test "a link to a file keeps the agent's words and opens the file's path" do
    assert refs("""
           [the parser](/srv/app/lib/parser.ex#L66-L70), [`parser.ex`](lib/parser.ex:66),
           [a plan](docs/the%20plan.md), [here](file:///tmp/out.txt), [](lib/none.ex) and
           [lib/ontic_web/live/thread_live.ex](/srv/app/lib/ontic_web/live/thread_live.ex#L3)
           """) == [
             {"the parser", "/srv/app/lib/parser.ex:66-70"},
             {"parser.ex", "lib/parser.ex:66"},
             {"a plan", "docs/the plan.md"},
             {"here", "/tmp/out.txt"},
             {"lib/none.ex", "lib/none.ex"},
             {"thread_live.ex", "/srv/app/lib/ontic_web/live/thread_live.ex:3"}
           ]

    for link <- [
          "[a](javascript:alert(1)/x)",
          "[b](//evil.test/x.ex)",
          "[c](/projects/none/such)",
          "[d](github.com/acme/x.ex)",
          "[e](https://acme.test/lib/x.ex)",
          "[f](README.md)",
          "[g](lib/x%00.ex)"
        ],
        do: assert(refs(link) == [], link)

    # Whatever a link holds stays text.
    html = Markdown.to_html(~S{[<b>x</b>](</tmp/"onclick=alert(1).txt>)})
    refute html =~ "<b>"
    refute html =~ ~s(" onclick)
    refute html =~ ~s("onclick)
  end

  @tag spec: "ontic.web.threads.req.evidence_fold"
  test "a trailing Evidence section leaves the prose as data and folds as Evidence · N" do
    run = "01a24b4e-6049-7bf0-a784-b7d1f3243a76"

    text =
      "The cause, in words.\n\n## Evidence\n\n- `lib/x.ex:12` - Maps exit 1\n- `#{run}` - The run\n- 96dfa23\n"

    assert Markdown.evidence(text) ==
             {"The cause, in words.",
              [
                %{ref: "lib/x.ex:12", what: "Maps exit 1"},
                %{ref: run, what: "The run"},
                %{ref: "96dfa23", what: nil}
              ]}

    d = doc(text)
    assert d |> LazyHTML.query("h2") |> Enum.empty?()

    assert d |> LazyHTML.query("details.md-evidence:not([open]) > summary") |> LazyHTML.text() =~
             "Evidence · 3"

    rows = LazyHTML.query(d, ".md-ev-list > li")

    assert rows |> LazyHTML.query(".md-ev-ref") |> Enum.map(&LazyHTML.text/1) == [
             "lib/x.ex:12",
             "01a2…3a76",
             "96dfa23"
           ]

    assert rows |> LazyHTML.query("[data-copy]") |> LazyHTML.attribute("data-copy") == [
             "lib/x.ex:12",
             run,
             "96dfa23"
           ]

    assert {_, [%{ref: "a/b.ex:1", what: "x"}]} =
             Markdown.evidence("Words.\n\n**References**\n- `a/b.ex:1` - x")

    for kept <- [
          "## Evidence\n\n- a\n\n## Next\n\nmore",
          "```\n## Evidence\n- a\n```",
          "## Evidence\n"
        ] do
      assert Markdown.evidence(kept) == {kept, []}
    end

    assert Markdown.to_html(text, evidence: false) =~ "<h2>Evidence</h2>"
  end

  @dense Path.expand("../fixtures/threads/diagnose_dense.json", __DIR__)

  @tag spec: [
         "ontic.web.threads.scenario.diagnose_dense",
         "ontic.web.threads.req.prose_references",
         "ontic.web.threads.req.evidence_fold"
       ]
  test "the dense Diagnose reply of 2026-12-07 shows no path or id whole, and written to the rule it folds its Evidence" do
    fixture = @dense |> File.read!() |> Jason.decode!()
    dense = fixture["messages"] |> List.last() |> Map.fetch!("text")
    parts = Markdown.parts(dense, id: "dense")
    d = parts |> html() |> LazyHTML.from_fragment()

    for code <- LazyHTML.query(d, "p > code, li > code, strong > code"),
        do: assert(Markdown.ref_kind(LazyHTML.text(code)) == :code, LazyHTML.text(code))

    shown = d |> LazyHTML.query("button.md-ref") |> Enum.map(&LazyHTML.text/1)
    assert Enum.all?(shown, &(String.length(&1) <= 24)), inspect(shown)

    for ref <-
          ~w(sources.ex:66-78 run_live/entries.ex:88 thread_l…/entries.ex:214 01a2…3a76 96df…c52a 7c19…1b94),
        do: assert(ref in shown, ref)

    assert for({:ref, ref, i} <- parts, do: {ref, i}) == [{"f-triage1", 0}]
    assert d |> LazyHTML.query("h2") |> Enum.count() == 1
    assert d |> LazyHTML.query("h3") |> Enum.count() == 1
    assert d |> LazyHTML.query(".md-evidence") |> Enum.empty?()

    ruled = fixture["ruled"] |> Markdown.parts(id: "ruled") |> html() |> LazyHTML.from_fragment()
    assert ruled |> LazyHTML.query(".md-evidence > summary") |> LazyHTML.text() =~ "Evidence · 9"
    assert ruled |> LazyHTML.query(".md-ref") |> Enum.empty?()
    assert ruled |> LazyHTML.query("h2") |> Enum.empty?()
  end

  @tag spec: "ontic.web.threads.req.rendered_markdown"
  test "nothing a link title or a fence's language holds becomes markup after the rewrites" do
    for text <- [
          "```<img/src=x/onerror=alert(1)>\nx\n```",
          ~s{[x](https://e.test "<pre><code><img src=x onerror=alert(1)></code></pre>")},
          ~s{| a | b |\n|---|---|\n| 1 | [x](https://e.test "</td><td><img src=x onerror=alert(1)></td>") |},
          ~s{| [x](https://e.test "</table>") | b |\n|---|---|\n| 1 | 2 |},
          ~s{[x](https://e.test "></a> 0123456789abcdef0123456789abcdef <img src=x onerror=alert(1)>")}
        ] do
      d = doc(text)
      assert LazyHTML.query(d, "img") |> Enum.empty?(), text
      assert LazyHTML.query(d, "[onerror]") |> Enum.empty?(), text
    end
  end

  # What the calling process spends, counted in reductions, not wall time:
  # the regex engine charges every step it backtracks to its caller.
  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, now} = Process.info(self(), :reductions)
    now - before
  end

  defp growth(build, run),
    do: reductions(fn -> run.(build.(100_000)) end) / reductions(fn -> run.(build.(10_000)) end)

  @tag spec: [
         "ontic.web.threads.req.linear_scanners",
         "ontic.web.threads.scenario.long_text_scans_linear"
       ]
  test "an open message's scans grow linearly with a run of markers or a delimiter of spaces" do
    open = &Markdown.parts(&1, open: true)

    for {name, build} <- [
          stars: &("x " <> String.duplicate("*", &1) <> "y"),
          backticks: &("x " <> String.duplicate("`", &1) <> "y"),
          delimiter: &("| a |\n" <> String.duplicate(" ", &1) <> "|-x\n")
        ] do
      assert growth(build, open) < 20, "#{name} grows faster than its text"
    end

    # The run still never shows while it arrives.
    assert [{:html, html}] = Markdown.parts("so **bo", open: true)
    refute html =~ "*"
  end

  describe "ticket ids" do
    @text """
    See app-q02.1639, `abc-y6v` and (bw-ev4). birch-api and cedar-eks are services, \
    `bw show app-q02.1` is a command, notes/app-q1.md and app-q02.md are files.

    [app-z9](https://example.test/app-z8) and https://example.test/app-z7, \
    <b onclick="x">app-ab1</b>

    ```
    app-f1
    ```
    """

    @tag spec: "ontic.web.threads.req.ticket_chips"
    test "a chip, file or id alone in its paragraph, list item or cell is marked, one beside words is not" do
      pieces = &for({:html, html} <- Markdown.parts(&1), into: "", do: html)
      link = "[Fix it](https://github.com/acme/app/blob/beadwork/issues/app-q2.json)"

      for text <- [
            "app-q1",
            "- app-q1",
            "- `app-q1`\n- words",
            "[[f-1a2b3c4d]]",
            link,
            "`lib/a.ex`",
            "- `lib/a.ex`",
            "0f3a1b2c-7d42-4e19-9c60-2f8d1e7a9c21",
            "| File | Lines |\n|:-:|---|\n| `lib/a.ex` | 3 |"
          ],
          do: assert(pieces.(text) =~ ~s(class="md-alone">), text)

      for text <- [
            "See app-q1.",
            "- app-q1: words",
            "app-q1 app-q2",
            "- `lib/a.ex` first",
            "`lib/a.ex` and `lib/b.ex`",
            "| File |\n|---|\n| `lib/a.ex` first |",
            "- app-q1\n  - words",
            "words"
          ],
          do: refute(pieces.(text) =~ "md-alone", text)

      for sheet <- [nil, "sheet"] do
        parts = Markdown.parts("- `lib/a.ex`", ref_sheet: sheet)
        assert html(parts) =~ ~s(<li class="md-alone"><button)
      end

      assert pieces.("- app-q1\n- See app-q2") =~ ~r/<li class="md-alone">.*<li>See/s
    end

    @tag spec: "ontic.web.threads.req.ticket_chips"
    test "an id in prose or alone in inline code is a ticket part; words, files, links and fences stay as written" do
      parts = Markdown.parts(@text)

      assert for({:ticket_ref, id, code?, i} <- parts, do: {id, code?, i}) == [
               {"app-q02.1639", false, 0},
               {"abc-y6v", true, 1},
               {"bw-ev4", false, 2},
               {"app-ab1", false, 3}
             ]

      html = html(parts)
      d = LazyHTML.from_fragment(html)
      assert html =~ "birch-api and cedar-eks are services"
      assert html =~ "<code>bw show app-q02.1</code>"
      assert html =~ ">notes/app-q1.md</button> and app-q02.md"
      assert html =~ "&lt;b onclick=" and html =~ "&lt;/b&gt;"
      assert d |> LazyHTML.query("a a") |> Enum.empty?()
      assert d |> LazyHTML.query("a") |> Enum.map(&LazyHTML.text/1) |> hd() == "app-z9"
      assert d |> LazyHTML.query("pre") |> LazyHTML.text() =~ "app-f1"

      # A page with no chips draws each id as it was written.
      assert Markdown.to_html(@text) == html

      assert Markdown.ticket_ids("app-q02.1639 [[f-abc12]] abc-y6v app-q02.1639") ==
               ~w(app-q02.1639 abc-y6v)
    end

    @tag spec: "ontic.web.threads.req.ticket_chips"
    test "a link to a ticket's page is a ticket part, and a path that is none stays words" do
      page = "See [the *slow* import](/tickets/app/app-kbb) and [](/tickets/my.app/app-q1.2?x=1)."

      assert Markdown.ticket_keys(page) == [
               {"/tickets/app", "app-kbb"},
               {"/tickets/my.app", "app-q1.2"}
             ]

      for opts <- [[], [entities: %{}]] do
        assert [
                 {{"/tickets/app", "app-kbb"}, {:link, "the slow import", "the slow import"}},
                 {{"/tickets/my.app", "app-q1.2"}, {:link, "app-q1.2", _}}
               ] =
                 for({:ticket_ref, key, link, _i} <- Markdown.parts(page, opts), do: {key, link})
      end

      # Where nothing knows the ticket its words are left, without the path.
      assert Markdown.to_html("[a <b>](/tickets/app/app-kbb)") =~ ">a &lt;b&gt;</p>"

      for bad <-
            ~w(/tickets/app /tickets/app/x /tickets/a/b/app-q1 /tickets//app-q1 //tickets/app/app-q1),
          do: assert(Markdown.ticket_keys("[it](#{bad})") == [], bad)
    end

    @tag spec: "ontic.web.threads.req.ticket_chips"
    test "an id without a digit is one only after a known prefix" do
      text = "Fixed oak-kbb and `oak-kbc`, not birch-api or oak-kbb.ex or lib/oak-kbd."
      refute Enum.any?(Markdown.parts(text), &match?({:ticket_ref, _, _, _}, &1))

      assert for(
               {:ticket_ref, id, code?, _i} <- Markdown.parts(text, tickets: ["oak"]),
               do: {id, code?}
             ) ==
               [{"oak-kbb", false}, {"oak-kbc", true}]

      # A slot's own words are no ids.
      assert [{:html, _}, {:ticket_ref, "app-q1", false, 0}, {:html, _}] =
               Markdown.parts("app-q1", tickets: ["ontic", "data"])
    end

    @tag spec: "ontic.web.threads.req.ticket_chips"
    test "agent text cannot forge a ticket slot, and Copy reply keeps the ids" do
      forged =
        Markdown.parts(
          ~s(<span class="ontic-ticket" data-ticket="x"></span><span class="ontic-ticket-code" data-ticket="y"></span>)
        )

      assert [{:html, html}] = forged
      assert html =~ "&lt;span class="

      assert Markdown.copy_text("Fixed [[f-a]], [[f-b]].") == "Fixed."

      assert Markdown.copy_text("Fixed `[[f-a]]`, `[[f-b]]`, then tested.") ==
               "Fixed, then tested."

      assert Markdown.copy_text("Fixed in app-q02.1639 [[f-abc12]].") == "Fixed in app-q02.1639."
    end
  end
end
