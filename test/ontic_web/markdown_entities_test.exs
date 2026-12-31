defmodule OnticWeb.MarkdownEntitiesTest do
  # Ontic's links in an agent's prose (ENTITY_LINKS1): what OnticWeb.Markdown
  # turns into an entity part, and everything it leaves as text.
  use ExUnit.Case, async: true

  @moduletag :web_threads

  alias Ontic.Search.PullRequests
  alias OnticWeb.{CardLinks, Markdown, PullLinks}

  @vocab %{
    "kiln" => :project,
    "triage" => :agent,
    "northwind-cedar" => :project,
    "triage-pm" => :agent
  }
  @known "0f3a1db6-709b-4f83-aa7f-74ab55f29c21"

  defp parts(text), do: Markdown.parts(text, entities: @vocab, ref_sheet: "thread-reference")

  defp entities(text),
    do: for({:entity, kind, key, label, _i} <- parts(text), do: {kind, key, label})

  defp html(text),
    do:
      Enum.map_join(parts(text), fn
        {:html, h} -> h
        _part -> ""
      end)

  @tag spec: "ontic.web.threads.req.entity_links"
  test "links a slug in bold, in code, bare with a dash, or by hand, and a UUID as a slot" do
    for {text, want} <- [
          {"Open **kiln** now.", [{:project, "kiln", "kiln"}]},
          {"Open `kiln` now.", [{:project, "kiln", "kiln"}]},
          {"See northwind-cedar today.", [{:project, "northwind-cedar", "northwind-cedar"}]},
          {"Ask triage-pm.", [{:agent, "triage-pm", "triage-pm"}]},
          {"[The kiln](/projects/kiln)", [{:project, "kiln", "The kiln"}]},
          {"[Triage](/agents/triage)", [{:agent, "triage", "Triage"}]},
          {"[thread](/chat/#{@known})", [{:chat, @known, "thread"}]},
          {"[run](/sessions/#{@known})", [{:session, @known, "run"}]},
          {"[PM](/chat/triage-pm)", [{:chat, "triage-pm", "PM"}]}
        ] do
      assert entities(text) == want, text
    end

    # A UUID becomes a slot carrying the shortened reference it reads as
    # when the page knows nothing by it.
    assert [{:html, _}, {:uuid_ref, @known, fallback, 0}, {:html, _}] = parts("Ran #{@known}.")
    assert fallback =~ "0f3a…9c21"

    assert [{:uuid_ref, @known, _, 0}] =
             for(p <- parts("`#{@known}`"), elem(p, 0) == :uuid_ref, do: p)
  end

  @tag spec: "ontic.web.threads.req.pull_links"
  test "a pull request is named by its address, its repo and number, or its number alone" do
    pulls = fn text ->
      for {:pull_ref, key, form, label, _i} <- parts(text), do: {key, form, label}
    end

    url = "https://github.com/octo/api/pull/12"

    for {text, want} <- [
          {"[The fix](#{url}) is in.", [{"octo/api#12", :link, "The fix"}]},
          {"See #{url}.", [{"octo/api#12", :address, "octo/api#12"}]},
          {"See octo/api#12.", [{"octo/api#12", :text, "octo/api#12"}]},
          {"#12, PR 13 and PR #14",
           [{"#12", :text, "#12"}, {"#13", :text, "PR 13"}, {"#14", :text, "PR #14"}]},
          {"`#12` then #12", [{"#12", :code, "#12"}, {"#12", :again, "#12"}]},
          {"[The fix](#{url}), so #12",
           [{"octo/api#12", :link, "The fix"}, {"#12", :again, "#12"}]}
        ] do
      assert pulls.(text) == want, text
    end

    for text <- [
          "[files](#{url}/files) [old](http://github.com/octo/api/pull/12)",
          "[x](https://github.com.evil.test/octo/api/pull/12)",
          "color #123abc, a#12, /x#12, #0, #12-3, `x #12`, item &#12;",
          "```\n#12\n```",
          "# About #12"
        ] do
      assert pulls.(text) == [], text
    end

    # What the page does not know reads as before.
    html = &Markdown.to_html(&1, entities: @vocab)
    assert html.("[The **fix**](#{url})") =~ ~r{<a href="#{url}" target="_blank"[^>]*>The fix<}
    assert html.(url) =~ ~s(class="md-url")
    assert html.("#12 and `#13`") =~ "#12 and <code>#13</code>"
    assert html.("octo/api#12") =~ ~s(<a href="#{url}")

    assert Markdown.to_html("[a](#{url}) #12") ==
             Markdown.to_html("[a](#{url}) #12", chips: false)
  end

  @tag spec: "ontic.web.threads.req.card_links"
  test "a decision card is named by its ref in the text alone" do
    cards = fn text -> for {:card_ref, ref, form, _i} <- parts(text), do: {ref, form} end

    assert cards.("You said yes in h-157. So h-157 and #12 are done, h-9 waits.") ==
             [{"h-157", :text}, {"h-157", :again}, {"h-9", :text}]

    for text <- [
          "`h-4` tall",
          "h-0",
          "oh-15",
          "h-15px",
          "h-15-2",
          "/h-15",
          "[h-15](/prs)",
          "# h-15"
        ],
        do: assert(cards.(text) == [], text)

    # Every machine counts its own cards.
    there = Map.put(@vocab, {:machine, "annex"}, :machine)

    for {text, want} <- [
          {"h-7 on annex, h-8 here", ["h-8"]},
          {"h-7 at Annex and h-8 on December 9", ["h-8"]},
          {"annex h-7, annex's h-9, h-8", ["h-8"]},
          {"h-7 on **annex** and h-8", ["h-8"]},
          {"on annex I saw h-8", ["h-8"]}
        ] do
      assert want == for({:card_ref, ref, _, _} <- Markdown.parts(text, entities: there), do: ref)
    end

    assert Markdown.to_html("Yes in h-157.", entities: @vocab) =~ "Yes in h-157."
    assert CardLinks.says(%{state: "Pay it"}, "h-157") == "h-157, Pay it"
  end

  @tag spec: "ontic.web.threads.req.pull_links"
  test "what a link leaves out follows in gray, and it opens an ended one too" do
    pull = %{number: 12, state: "merged"}

    for {words, says} <- [
          {"The fix", "#12, merged"},
          {"Fix #12", "merged"},
          {"Fix 412", "#12, merged"}
        ],
        do: assert(PullLinks.says(pull, words) == says)

    assert PullLinks.says(%{pull | state: nil}, "PR 12") == nil

    at = ~U[2026-12-09 16:12:00Z]
    since = %{word: "Merged", at: at, lasts?: false}

    assert PullLinks.hover(%{title: "Fix it", since: since}) ==
             "Fix it\nMerged " <> Ontic.Stamp.exact(at)

    assert PullLinks.hover(%{title: "Fix it"}) == "Fix it"
    assert PullLinks.hover(%{title: nil, since: nil}) == nil
    assert PullRequests.path(:active, "octo/api #12", "w1") == "/prs?item=w1"

    assert PullRequests.path(:merged, "octo/api #12", "w1") ==
             "/prs?state=ended&q=octo%2Fapi+%2312&item=w1"
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "a main page with its filters is a link, one Ontic does not have says so" do
    for {url, href} <- [
          {"/artifacts?q=agent+draws", "/artifacts?q=agent+draws"},
          {"/artifacts?item=p-0011aabb", "/artifacts?item=p-0011aabb"},
          {"/prs?state=ready&onload=x", "/prs?state=ready"},
          {"/schedules", "/schedules"},
          {"/tickets?board=payments&q=late", "/tickets?board=payments&q=late"},
          {"/instances/annex/chat/triage-pm", "/instances/annex/chat/triage-pm"}
        ] do
      assert entities("[See it](#{url})") == [{:page, href, "See it"}], url
    end

    for {text, words} <- [
          {"[The list](/reports?q=late)", "The list" <> Markdown.aside(Markdown.nowhere())},
          {"[Set it](/settings/none)", "Set it" <> Markdown.aside(Markdown.nowhere())},
          {"[a](//evil.com/artifacts)", "a"}
        ] do
      assert entities(text) == [], text
      assert html(text) =~ "<p>#{words}</p>", text
    end

    # A file on disk is no page. Its words open its path.
    for {link, path} <- [
          {"[core.ex](/srv/app/lib/core.ex)", "/srv/app/lib/core.ex"},
          {"[mix.exs](/mix.exs)", "/mix.exs"}
        ] do
      assert entities(link) == [], link
      assert html(link) =~ ~s(data-prose-ref="#{path}"), link
    end

    for url <- ["/artifacts?q=%00", "/artifacts/../login", "/artifacts#x"],
        do: assert(entities("[a](#{url})") == [], url)
  end

  @tag spec: "ontic.web.threads.req.entity_links"
  test "agent HTML, forged slots, and unsafe or disallowed links stay escaped or unlinked" do
    for disallowed <- [
          "```\nnorthwind-cedar\n**kiln**\n```",
          "[a](//evil.com/projects/kiln) [b](/projects/../x) [e](javascript:alert(1))",
          "[g](/projects/kiln/) [h](/projects/fo%72ge) [j](/sessions/not-an-id)"
        ] do
      assert entities(disallowed) == [], disallowed
      refute html(disallowed) =~ ~s(href="/), disallowed
    end

    text =
      ~s(<a href="/projects/kiln">x</a> <span class="ontic-entity-0"></span> ) <>
        ~s|<span class="ontic-uuid-0"></span> [x](/projects/kiln "t\\"onclick=x")|

    found = parts(text)
    # Only the link by hand is an entity; the forged slots are words.
    assert [{:project, "kiln", "x"}] = for({:entity, k, key, l, _} <- found, do: {k, key, l})
    assert for({:uuid_ref, _, _, _} = p <- found, do: p) == []
    html = html(text)
    assert html =~ "&lt;a href="
    assert html =~ "&lt;span class="
    refute html =~ ~s(<a href="/projects)
    refute html =~ "onclick"
  end

  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, now} = Process.info(self(), :reductions)
    now - before
  end

  defp growth(build, run),
    do: reductions(fn -> run.(build.(100_000)) end) / reductions(fn -> run.(build.(10_000)) end)

  @tag spec: ["ontic.web.threads.req.linear_scanners", "ontic.web.threads.req.entity_links"]
  test "the entity scan grows linearly with slugs, dashes, near misses and links" do
    for {name, build} <- [
          slugs: &String.duplicate("northwind-cedar ", div(&1, 18)),
          dashes: &String.duplicate("a-", div(&1, 2)),
          near: &String.duplicate("northwind-atlax ", div(&1, 18)),
          long: &String.duplicate("a", &1),
          links: &String.duplicate("[x](/projects/kiln) ", div(&1, 21)),
          uuids: &String.duplicate(@known <> " ", div(&1, 37))
        ] do
      assert growth(build, &parts/1) < 20, "#{name} parts grow faster than the text"
      assert growth(build, &Markdown.entity_keys/1) < 20, "#{name} keys grow faster than the text"
    end
  end
end
