defmodule OnticWeb.Markdown do
  @moduledoc """
  An agent's prose as HTML (ontic.web.threads.req.rendered_markdown).

  CommonMark with GFM tables, strikethrough and bare URLs, through MDEx.
  Agent text is untrusted: raw HTML in it renders as escaped text, a link
  keeps only an http, https or mailto destination and opens in a new tab
  with `rel="noopener noreferrer"`, an image becomes a link to it, and the
  output goes through MDEx's sanitizer. Headings carry no ids, so ids never
  repeat across messages.

  After sanitizing, the HTML changes in six places (thread layout C,
  docs/design/STYLE.md, Threads and prose): each line of fenced code is a
  span with its indent as `--i`, so a wrapped line hangs inside it, under
  a bar with the language and Copy, and a fence over 30 lines shows 20 and
  "Show all n lines" (a fence still being written: below); a table gets `cols-N` and every cell after the first
  its header as `data-label` (`data-short` for a short column), so CSS
  reads it as records when its column is narrow; a bare URL reads short
  (`Ontic.Activity.short_url/1`) with breaks after each "/" and keeps its
  full href; every link to the web ends in the mark of a link that leaves
  Ontic, and app.css shows its address on hover and focus; and a reference reads short. Inline code that is a
  file path shows its name and line (`sources.ex:66-78`, its parent
  folder too when two paths in the reply share a name, the whole path when
  it is 24 characters or fewer, and a name still past 24 cut in the middle
  to 24, `202612071200…_tokens.exs`, so a reference sits on one line), and
  a tap opens a sheet with the full path and Copy. The sheet's markup
  goes after the block the path sits in, and on the desk it opens right
  under the path, or above it when the room under it is short. A bare
  path in the text reads the same when it ends in a file name with an
  extension or starts at a place on disk, so and/or, a branch and a page's
  address stay words. A link to a file keeps its words and opens that sheet
  with the file's path. An id, in inline code or
  bare in the text (a UUID, 12 or more hex digits with a digit and a
  letter, or an opaque token, `opaque?/1`), shows cut to its first and
  last four characters, and a tap copies it whole with a Copied tip. Other
  inline code stays code; past 24 characters it may break after each / . _
  and ::, and shorter it moves to the next line whole.
  Copy controls carry `data-copy` or `data-copy-code` for app.js's one
  handler.

  A reply's Evidence or References section (`evidence/1`) leaves the
  prose and renders folded at its end as "Evidence · N", each item what it
  shows over its reference, with Copy. Whatever follows its items (a
  closing question, a paragraph, a fence) stays in the prose.

  A bw ticket id (`ticket_ids/1`), bare in the text or alone in inline
  code, outside fences and links, becomes a `{:ticket_ref, id, code?, i}`
  part, so the caller draws a chip for a ticket it knows and the id as
  written, text or code, for one it does not. The scan is pure: what a
  ticket is, the caller decides. For a Beadwork link the key is {repo, id} and the third field is
  {:link, label, sanitized_anchor}, so a board change can restore the
  original link without parsing the message again.

  `parts/2` answers the HTML in pieces around each `[[f-...]]` marker
  outside code, so the caller draws each marker as a citation chip. Before
  parsing, each marker becomes a token built on a random nonce, so markdown
  never reads its brackets and agent text cannot guess one. A token in a
  text node becomes a slot, a span only this module writes, swapped for the
  chip after sanitizing, so agent text cannot forge a chip. A token
  anywhere else, inline code and fences included, turns back into the
  marker's literal text. A link to a part of a page, `[checks failing](#a7)`, becomes
  `span.ontic-ink-a22`, plain words that assets/js/ink.js draws around in the ask window. A table sits in its own sideways scroll box
  (`.md-table`).

  An open message is a streaming prefix: it renders with auto_close, so an
  unclosed fence shows as a growing code block, and a marker, emphasis or
  backticks still arriving at its end are left out, and so is a table
  still arriving: a trailing block of "|" lines with no whole delimiter row
  yet, or the row still being written. The fence still being written
  (`data-open`) keeps every line, and CSS shows its last 20 rows at a fixed
  height, so it never shrinks under the reader and each new line comes in
  at its bottom; over 30 lines it reads "Show all n lines so far". Once
  it closes it folds like any other fence.

  Each `parts/2` call is the telemetry span `[:ontic, :markdown, :parts]`.
  Its stop event measures the bytes of text it was handed (`:bytes`) beside
  the duration, with `:open` in the metadata, so a thread's markdown cost
  reads as bytes parsed (ontic.web.threads.req.thread_cost).
  """

  import Phoenix.Component, only: [sigil_H: 2]
  import OnticWeb.Components.Surfaces, only: [sheet: 1]
  import OnticWeb.CoreComponents, only: [button: 1, icon: 1]

  alias Ontic.Bw.Store
  alias Ontic.MarkdownBlocks
  alias OnticWeb.{BuildLinks, CardLinks, CommitLinks, OutsideLinks, PageLinks, PullLinks}

  @marker ~r/\[\[(f-\w+)\]\]/
  # The start of a marker still arriving at the end of a streaming prefix.
  @partial ~r/\[(\[(f(-\w*)?)?\]?)?$/
  # Emphasis, strikethrough or backticks still arriving at the end of a
  # streaming prefix: left out, so they never flash as text or a rule. The
  # run is matched from its first marker only, so a long run of markers
  # costs one pass, not one per marker (ontic.web.threads.req.linear_scanners).
  @dangling ~r/(?<![*_~`])[*_~`]+$/

  @schemes ~w(http https mailto)
  @nowhere "Not reachable from here"

  @extension [strikethrough: true, table: true, autolink: true]

  @sanitize MDEx.Document.default_sanitize_options()
            |> Keyword.merge(
              url_schemes: @schemes,
              # Every link the walk keeps has a scheme, so a relative URL
              # that got past it is dropped rather than followed in Ontic.
              url_relative: :deny,
              rm_tags: ["img"],
              set_tag_attribute_values: %{"a" => %{"target" => "_blank"}}
            )

  @type ticket_key :: String.t() | {String.t(), String.t()}
  @type part ::
          {:html, String.t()}
          | {:ref, String.t(), non_neg_integer()}
          | {:ticket_ref, ticket_key(), boolean() | {:link, String.t(), String.t()},
             non_neg_integer()}
          | {:entity, entity_kind(), String.t(), String.t(), non_neg_integer()}
          | {:uuid_ref, String.t(), String.t(), non_neg_integer()}
          | {:pull_ref, PullLinks.key(), pull_form(), String.t(), non_neg_integer()}
          | {:card_ref, CardLinks.key(), :text | :again, non_neg_integer()}
          | {:commit_ref, CommitLinks.key(), :text | :code, String.t(), non_neg_integer()}
          | {:build_ref, BuildLinks.key(), String.t(), String.t(), non_neg_integer()}
          | {:outside_ref, OutsideLinks.key(), pull_form(), String.t(), String.t(),
             non_neg_integer()}

  @typedoc """
  How a pull request was named: by a link with words, by its bare address, by its number in the
  text or in inline code, or by a number that the reply linked before.
  """
  @type pull_form :: :link | :address | :text | :code | :again

  @type entity_kind :: :project | :agent | :chat | :session | :page

  # A project's or agent's slug, as Ontic stores it.
  @entity_slug "[a-z0-9][a-z0-9-]{0,62}"
  # A link that opens a page in Ontic: exactly /projects/<slug>,
  # /agents/<slug>, /chat/<slug or thread id> or /sessions/<session id>,
  # nothing after it. A query, a fragment, a dot, a percent, a backslash,
  # a capital letter, a second slash or a scheme reads as no entity.
  @internal ~r"\A/(projects|agents|chat|sessions)/(#{@entity_slug})\z"
  @session_id ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @link_target ~r"\]\([ \t]*+(/(?:projects|agents|chat|sessions)/[^\s)]{1,80}+)"
  @uuid_word ~r/(?<![0-9A-Za-z-])[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?![0-9A-Za-z-])/
  # A word that could be a slug, with the same edges as a ticket id. The
  # run is possessive and bounded, so a scan does a fixed amount of work
  # per character (ontic.web.threads.req.linear_scanners); a word is a
  # slug only when the vocabulary holds it.
  @slug_word ~r/(?<![\w.\/@:#-])[a-z0-9][a-z0-9-]{0,62}+(?![\w\/-]|\.\w)/

  # A bw ticket id: a prefix, a dash and a short id with a digit in it or
  # in a child number (app-q02.1639, app-y6v, app-abc.2), so words such as
  # sample-api stay words. Every piece is bounded, so a scan does a fixed
  # amount of work per character (ontic.web.threads.req.linear_scanners).
  @ticket_id "[a-z][a-z0-9]{0,15}-(?=[a-z0-9]{0,12}\\.?\\d)[a-z0-9]{2,12}(?:\\.\\d{1,6}){0,4}"
  @ticket ~r/(?<![\w.\/@:#-])(#{@ticket_id})(?![\w\/-]|\.\w)/
  @ticket_code ~r/\A#{@ticket_id}\z/

  # An id without a digit, such as app-kbb, reads as one only after the prefix of a known
  # board (`Ontic.Bw.Store.prefixes/0`), so other words with a dash stay words.
  @worded ~r/(?<![\w.\/@:#-])([a-z][a-z0-9]{0,15})-[a-z]{2,12}(?![\w\/-]|\.\w)/
  @any_ticket ~r/#{Regex.source(@ticket)}|#{Regex.source(@worded)}/
  # The page of a ticket in Ontic, as `OnticWeb.PageLinks.ticket/1` takes it apart.
  @page_scan ~r"(?<![\w.\/:-])(/tickets/[^\s/?#()<>\"']{1,80}+/[a-z0-9.-]{3,60}+)(?=[?#\s)>\"']|\z)"

  # bw-url writes GitHub blob links. The explicit path also identifies
  # tickets whose short id has no digit, unlike a word in prose.
  @issue_url ~r"(?i:https://github\.com)/([\w.-]++/[\w.-]++)/blob/[\w.-]++(?:/[\w.-]++)*?/issues/([a-z][a-z0-9]{0,15}-[a-z0-9]{2,12}(?:\.\d{1,6}){0,4})\.json"
  # Only the delimited href needs the query. Scanning it here could revisit
  # the same suffix for every URL embedded in it.
  @ticket_scan ~r/#{Regex.source(@ticket)}|#{Regex.source(@issue_url)}(?=[?#\s)>"']|\z)/
  @span_slot ~r/<span class="ontic-(?:chip-(\d+)|entity-(\d+)|uuid-(\d+)|ticket(-code)?" data-ticket="([a-z0-9.\-]+))"><\/span>/
  @link_slot ~r/<a href="#{Regex.source(@issue_url)}(?:[?#][^"<>\s]*+)?"(?![^>]*class="md-url")[^>]*>(.*?)<\/a>/s
  @slot ~r/#{Regex.source(@span_slot)}|#{Regex.source(@link_slot)}/s
  # A paragraph, list item or cell that holds one slot, file or id and no
  # words. In a list item the file's sheet, a div, stands behind it.
  @one_link ~r/<a href="#{Regex.source(@issue_url)}[^>]*>[^<]*+(?:<(?!\/a>)[^<]*+)*+<\/a>/
  @one_ref ~r/<button [^>]*class="md-ref[^>]*>[^<]*+(?:<(?!\/button>)[^<]*+)*+<\/button>/
  @one ~r/#{Regex.source(@span_slot)}|#{Regex.source(@one_link)}|#{Regex.source(@one_ref)}/
  @alone ~r/<(p|li|td)\b([^>]*)>(?=\s*(?:#{Regex.source(@one)})\s*<(?:\/\g{1}>|div\b))/

  @doc false
  def issue_key(url) do
    case Regex.run(~r/\A#{Regex.source(@issue_url)}(?:[?#].*)?\z/, url) do
      [_, repo, id] -> {String.downcase(repo), id}
      _ -> PageLinks.ticket(url)
    end
  end

  @doc false
  def mentions_slug?(text, vocab) do
    Enum.any?(Regex.scan(@slug_word, text), fn [slug] -> Map.has_key?(vocab, slug) end)
  end

  @doc "The words of `text` that `vocab` holds, once each. Which of them link, `parts/2` decides."
  @spec slugs(String.t(), %{String.t() => term()}) :: [String.t()]
  def slugs(text, vocab) do
    for [slug] <- Regex.scan(@slug_word, text), is_map_key(vocab, slug), uniq: true, do: slug
  end

  @doc """
  The ticket id pattern with its word boundaries, as a source string the
  browser's RegExp reads, so the quick drawer's screen scan finds exactly
  the ids a reply would draw as chips.
  """
  @spec ticket_pattern() :: String.t()
  def ticket_pattern, do: Regex.source(@ticket)

  @doc """
  The bw ticket ids `text` names, in order and once each: the ids the
  thread looks up, so a reply's chips know their tickets.
  """
  @spec ticket_ids(String.t() | nil) :: [String.t()]
  def ticket_ids(text), do: text |> ticket_keys() |> Enum.map(&ticket_id/1) |> Enum.uniq()

  @doc "Board lookup keys. A GitHub link can resolve only within its named repository."
  @spec ticket_keys(String.t() | nil) :: [ticket_key()]
  def ticket_keys(nil), do: []

  def ticket_keys(text) do
    text = Regex.replace(@marker, text, "")

    ids =
      @ticket_scan
      |> Regex.scan(text, capture: :all_but_first)
      |> Enum.map(fn
        [id] -> id
        ["", repo, id] -> {String.downcase(repo), id}
      end)

    pages = for [_, url] <- Regex.scan(@page_scan, text), key = PageLinks.ticket(url), do: key
    prefixes = Store.prefixes()
    worded = for [id, prefix] <- Regex.scan(@worded, text), prefix in prefixes, do: id
    Enum.uniq(ids ++ pages ++ worded)
  end

  @doc false
  def ticket_id({_repo, id}), do: id
  def ticket_id(id), do: id

  @doc """
  The pages `text` links by hand and the UUIDs it names, as
  `{:project | :agent | :chat | :session, key}`, `{:uuid, id}`, `{:pull, key}`,
  `{:card, ref}`, `{:commit, key}`, `{:build, version}` and `{:outside, key}`, once each: what a
  page looks up so the reply's links and chips know their targets (ontic.web.threads.req.entity_links). The scan is pure.
  """
  @spec entity_keys(String.t() | nil) :: [
          {entity_kind() | :uuid | :pull | :card | :commit | :build | :outside, String.t()}
        ]
  def entity_keys(nil), do: []

  def entity_keys(text) do
    links =
      for [_all, url] <- Regex.scan(@link_target, text),
          {kind, key} <- [internal(url)],
          do: {kind, key}

    paths =
      for {at, size, _path} <- page_paths(text),
          {kind, key} when kind != :page <- [internal(binary_part(text, at, size))],
          do: {kind, key}

    uuids = for [id] <- Regex.scan(@uuid_word, text), do: {:uuid, id}
    pulls = for key <- PullLinks.keys(text), do: {:pull, key}
    cards = for key <- CardLinks.keys(text), do: {:card, key}
    commits = for key <- CommitLinks.keys(text), do: {:commit, key}
    builds = for key <- BuildLinks.keys(text), do: {:build, key}
    outside = for key <- OutsideLinks.keys(text), do: {:outside, key}
    Enum.uniq(links ++ paths ++ uuids ++ pulls ++ cards ++ commits ++ builds ++ outside)
  end

  # The path of a thing in Ontic that stands in the text with no link around it.
  @page_path ~r"(?<![\w.@/:#~)\]=\x22'-])(?:/instances/[A-Za-z0-9][A-Za-z0-9_-]{0,62})?/(?:projects|agents|chat|sessions)/[a-z0-9][a-z0-9-]{0,62}+(?![\w/?#-]|\.\w)"

  defp page_paths(text) do
    if String.contains?(text, "/") do
      for [{at, size}] <- Regex.scan(@page_path, text, return: :index),
          do: {at, size, {:path, binary_part(text, at, size)}}
    else
      []
    end
  end

  @doc """
  The page an internal link names, as `{kind, key}`, or nil: exactly
  `/projects/<slug>`, `/agents/<slug>`, `/chat/<slug or thread id>` or
  `/sessions/<session id>`, with a slug of lowercase letters, digits and
  dashes. Another page of Ontic is `{:page, href}`, its address checked and
  built again by `OnticWeb.PageLinks.href/1`.
  """
  @spec internal(String.t() | nil) :: {entity_kind(), String.t()} | nil
  def internal(url) when is_binary(url) do
    case Regex.run(@internal, url, capture: :all_but_first) do
      ["projects", slug] -> {:project, slug}
      ["agents", slug] -> {:agent, slug}
      ["chat", key] -> {:chat, key}
      ["sessions", id] -> if Regex.match?(@session_id, id), do: {:session, id}
      nil -> if href = PageLinks.href(url), do: {:page, href}
    end
  end

  def internal(_url), do: nil

  @doc """
  A message's markdown as Copy reply copies it: fact markers dropped, since
  they mean nothing outside Ontic.
  """
  @spec copy_text(String.t()) :: String.t()
  def copy_text(text) do
    Regex.replace(
      ~r/(?<![ \t])[ \t]*`?\[\[f-\w+\]\]`?(?:[ \t]*,[ \t]*`?\[\[f-\w+\]\]`?)*/,
      text,
      ""
    )
  end

  @doc """
  `text` as HTML parts: `{:html, safe_html}` and `{:ref, "f-...", i}` for
  the `i`th marker, in order. Options: `open: true` for a message still
  streaming, `chips: false` to leave markers as text, `id` to prefix the
  ids of the reference sheets (one per message on a page; by default one
  made from the text), `evidence: false` to keep a trailing Evidence
  section in the prose, and `breaks: true` to draw each line break as one.

  `entities: %{slug => :project | :agent}` turns on Ontic's links
  (ontic.web.threads.req.entity_links). A link to exactly one of Ontic's
  pages (`internal/1`) becomes `{:entity, kind, key, label, i}` and never
  an `<a>`, so agent text never writes an href; the page builds it. A
  slug the vocabulary holds becomes one too, its first mention in the
  reply only: one with a dash or a digit bare in the text, and any slug,
  one-word ones such as forge included, when it is the whole of a bold run
  or of inline code. Nothing links inside a fence, a link or a heading. A
  UUID becomes `{:uuid_ref, id, html, i}`, `html` being the shortened
  reference it reads as when the page knows no thread or session by it.
  A pull request, by its address on GitHub, as `owner/repo#12` or by its number alone, becomes
  `{:pull_ref, key, form, label, i}` (`OnticWeb.PullLinks`), and `pull_html/3` draws one the
  page does not know. The ref of a decision card in the text becomes `{:card_ref, ref, form, i}`
  (`OnticWeb.CardLinks`). In inline code it stays code, where h-4 is a height.
  What may be a commit becomes `{:commit_ref, key, form, html, i}` (`OnticWeb.CommitLinks`), and
  what may be a build of Ontic `{:build_ref, version, label, html, i}` (`OnticWeb.BuildLinks`),
  in the text or alone in inline code. `html` is how it reads when the page knows none. So it is
  with an issue of Jira, a message of Slack and an error of Sentry, by its id or its address:
  `{:outside_ref, key, form, label, html, i}` (`OnticWeb.OutsideLinks`).

  `tickets: [prefix]` are prefixes of ticket ids that this machine has no board for, such as
  those of a linked machine.
  """
  @spec parts(String.t() | nil, keyword()) :: [part()]
  def parts(text, opts \\ [])
  def parts(nil, _opts), do: []

  def parts(text, opts) do
    open? = Keyword.get(opts, :open, false)
    measure_parts(byte_size(text), open?, fn -> render(text, open?, opts) end)
  end

  defp measure_parts(bytes, open?, fun) do
    :telemetry.span([:ontic, :markdown, :parts], %{bytes: bytes, open: open?}, fn ->
      {fun.(), %{bytes: bytes}, %{bytes: bytes, open: open?}}
    end)
  end

  # A render cut needs a blank line and proof that the next line cannot
  # continue a container. The runtime may release text sooner than this.
  @render_continuation ~r/\A(?:[ \t]|(?:[-+*]|\d{1,9}[.)])(?:[ \t]|\z))/
  @render_fence ~r/\A {0,3}(`{3,}+(?![^`]*`)|~{3,}+)(.*)\z/
  @render_title ~r/\A {0,3}(?:\#{1,6}(?:[ \t]|\z)|\*\*[^*]+\*\*:?\s*\z)/

  @doc "Splits Markdown into finished render blocks and the tail still open to changes."
  @spec blocks(binary()) :: {[binary()], binary()}
  def blocks(text) do
    if whole_document?(text), do: {[], text}, else: render_blocks(text)
  end

  # Reference definitions can affect earlier blocks. HTML blocks may also
  # cross a blank line, even though we escape their HTML when rendering.
  @document_line ~r/^[ \t]*+(?:(?:>|(?:[-+*]|\d{1,9}[.)])(?=[ \t]))[ \t]*+)*+(?:\[[^\]\n]+\]:|<)/m
  defp whole_document?(text) do
    String.contains?(text, "\r") or
      (Regex.match?(@document_line, text) and document_syntax_outside_fence?(text))
  end

  defp document_syntax_outside_fence?(text) do
    text
    |> String.split("\n")
    |> Enum.reduce_while(nil, fn line, fence ->
      if fence == nil and Regex.match?(@document_line, line),
        do: {:halt, :whole},
        else: {:cont, render_fence(line, fence)}
    end)
    |> Kernel.==(:whole)
  end

  defp render_blocks(text) do
    {cuts, _offset, blank?, title?, fence, content?, continuation?} =
      text
      |> String.split("\n")
      |> Enum.reduce({[], 0, false, false, nil, false, false}, &render_line/2)

    cuts =
      if blank? and not title? and fence == nil and content? and not continuation? and
           String.ends_with?(text, "\n\n"),
         do: [byte_size(text) | cuts],
         else: cuts

    {finished, offset} =
      Enum.map_reduce(Enum.reverse(cuts), 0, fn cut, from ->
        {binary_part(text, from, cut - from), cut}
      end)

    {finished, binary_part(text, offset, byte_size(text) - offset)}
  end

  defp render_line(line, {cuts, offset, blank?, title?, fence, content?, continuation?}) do
    blank_line? = Regex.match?(~r/\A[ \t]*\z/, line)
    next = offset + byte_size(line) + 1

    cond do
      blank_line? ->
        {cuts, next, true, title?, fence, content?, continuation?}

      fence != nil ->
        {cuts, next, false, false, render_fence(line, fence), true, continuation?}

      true ->
        # The last line may still be a partial list marker, such as "1".
        # Wait until the first token has ruled out a list continuation.
        continues? = Regex.match?(@render_continuation, line)

        cut? =
          blank? and not title? and content? and
            not (continuation? and (continues? or Regex.match?(~r/\A\d{1,9}\z/, line)))

        {if(cut?, do: [offset | cuts], else: cuts), next, false,
         Regex.match?(@render_title, line), render_fence(line, nil), true,
         continues? or (continuation? and not cut?)}
    end
  end

  defp render_fence(line, open) do
    case Regex.run(@render_fence, line, capture: :all_but_first) do
      [<<mark, _::binary>> = run, rest] ->
        case open do
          nil -> {mark, byte_size(run)}
          {^mark, width} when byte_size(run) >= width -> if String.trim(rest) != "", do: open
          _ -> open
        end

      nil ->
        open
    end
  end

  @doc false
  # `opts` takes `ref_sheet` and `entities` as `parts/2` does; a bare
  # string is the ref sheet alone.
  def reply_blocks(text, id, open?, previous, opts) when is_binary(opts) or is_nil(opts),
    do: reply_blocks(text, id, open?, previous, ref_sheet: opts)

  def reply_blocks(text, id, open?, previous, opts) do
    opts = Keyword.take(opts, [:ref_sheet, :entities, :tickets])
    # Keep only the finished prefix in the cache. An idle release can show
    # part of the next block, whose id will stay the same when it settles.
    # The cache keeps the entities the finished blocks linked, so only a
    # first mention links across the whole reply.
    {from, finished, whole?, seen} = previous || {0, [], false, MapSet.new()}
    tail = binary_part(text, from, byte_size(text) - from)
    whole? = whole? or whole_document?(tail)

    {tail, from, finished, seen} =
      if whole?, do: {text, 0, [], MapSet.new()}, else: {tail, from, finished, seen}

    {before, after_evidence} = reply_prose(tail, open?)
    {settled, tail} = if whole?, do: {[], before}, else: render_blocks(before)
    {rendered, seen} = render_settled(settled, id, length(finished), opts, seen)
    from = from + Enum.reduce(settled, 0, &(byte_size(&1) + &2))
    finished = finished ++ rendered
    tail = join_prose(tail, after_evidence)

    shown =
      if String.trim(tail) == "",
        do: finished,
        else: finished ++ [reply_block(tail, id, length(finished), open?, opts, seen)]

    {shown, {from, finished, whole?, seen}}
  end

  defp render_settled([], _id, _from, _opts, seen), do: {[], seen}

  # Parse all the new closed blocks in one pass. Comrak gives each node its
  # source line, so the HTML can use the same cuts as the source.
  defp render_settled(blocks, id, from, opts, seen) do
    source = IO.iodata_to_binary(blocks)

    measure_parts(byte_size(source), false, fn ->
      {text, markers} = tokens(source, true)
      doc = MDEx.parse_document!(text, extension: @extension)

      {parts, {_line, _rest, seen}} =
        blocks
        |> Enum.with_index(from)
        |> Enum.map_reduce({1, doc.nodes, seen}, fn {block, i}, {line, remaining, seen} ->
          next = line + length(:binary.matches(block, "\n"))

          {nodes, remaining} =
            Enum.split_while(remaining, fn %{sourcepos: %{start: {start, _column}}} ->
              start < next
            end)

          block_id = "#{id}-b#{i}"
          opts = Keyword.merge(opts, id: block_id, seen: seen)
          {parts, seen} = render_doc(%{doc | nodes: nodes}, markers, false, [], opts)
          {{block_id, parts}, {next, remaining, seen}}
        end)

      {parts, seen}
    end)
  end

  defp reply_block(text, id, index, open?, opts, seen) do
    id = "#{id}-b#{index}"
    opts = Keyword.merge(opts, id: id, open: open?, evidence: false)
    {id, parts(text, Keyword.put(opts, :seen, seen))}
  end

  defp render(text, open?, opts) do
    # Read before the strips below, which take a closing fence that ends the
    # text with one newline for backticks still arriving.
    open_fence? = open? and open_fence?(text)

    text =
      if open?,
        do:
          text
          |> String.replace(@partial, "")
          |> String.replace(@dangling, "")
          |> hold_table(),
        else: text

    id = sheet_prefix(Keyword.get(opts, :id), text)

    {text, items} =
      if Keyword.get(opts, :evidence, true), do: evidence(text), else: {text, []}

    {text, markers} = tokens(text, Keyword.get(opts, :chips, true))

    doc = MDEx.parse_document!(text, extension: @extension, auto_close: open?)
    {parts, _seen} = render_doc(doc, markers, open_fence?, items, Keyword.put(opts, :id, id))
    parts
  end

  # The parts and the entities linked so far, so the next block of the
  # same reply links only first mentions.
  defp render_doc(doc, markers, open_fence?, items, opts) do
    links? = Keyword.has_key?(opts, :entities)
    seen = Keyword.get(opts, :seen) || MapSet.new()
    {doc, acc} = walk(doc, markers, Keyword.get(opts, :entities), seen)

    {html, uuids} =
      doc
      |> MDEx.to_html!(
        extension: @extension,
        render: [escape: true, hardbreaks: Keyword.get(opts, :breaks, false)],
        sanitize: @sanitize
      )
      |> quote_attributes()
      |> code_blocks(open_fence?)
      |> tables()
      |> links_out()
      |> references(%{
        id: sheet_prefix(Keyword.fetch!(opts, :id), ""),
        sheet: Keyword.get(opts, :ref_sheet),
        files: acc.files,
        prefixes: Store.prefixes() ++ Keyword.get(opts, :tickets, []),
        uuids: if(links?, do: [])
      })

    {fold, refs} = evidence_html(items, acc.refs)

    parts =
      html
      |> literal(markers)
      |> Kernel.<>(fold)
      |> alone()
      |> split(refs, written(acc.entities, opts), uuids)

    {parts, acc.seen}
  end

  defp sheet_prefix(nil, text), do: "md-" <> Integer.to_string(:erlang.phash2(text), 36)
  defp sheet_prefix(id, _text), do: Regex.replace(~r/[^A-Za-z0-9_-]/, id, "-")

  # Each marker as "<nonce>N<i>E", and the markers with the nonce's regex.
  defp tokens(text, false), do: {text, nil}

  defp tokens(text, true) do
    nonce = for _ <- 1..12, into: "", do: <<Enum.random(?a..?z)>>

    {pieces, refs} =
      @marker
      |> Regex.split(text, include_captures: true)
      |> Enum.map_reduce([], fn piece, refs ->
        case Regex.run(@marker, piece) do
          [^piece, ref] -> {"#{nonce}N#{length(refs)}E", [ref | refs]}
          _ -> {piece, refs}
        end
      end)

    {IO.iodata_to_binary(pieces),
     %{token: Regex.compile!(nonce <> "N(\\d+)E"), refs: List.to_tuple(Enum.reverse(refs))}}
  end

  # A token outside a text node reads as the marker it stands for.
  defp literal(html, nil), do: html

  defp literal(html, markers),
    do: Regex.replace(markers.token, html, fn _all, i -> "[[" <> ref(markers, i) <> "]]" end)

  defp ref(markers, i), do: elem(markers.refs, String.to_integer(i))

  @doc """
  The parts' HTML with each marker as its ref in text, for a caller with no chips. With `from`,
  the linked machine whose agent wrote `text`, or nil for this one, a link to a page of Ontic opens
  that page (`OnticWeb.PageLinks.place/2`). Without it such a link is its words alone.
  """
  @spec to_html(String.t() | nil, keyword()) :: String.t()
  def to_html(text, opts \\ []) do
    {from, opts} = Keyword.pop(opts, :from, :unknown)
    opts = if from == :unknown, do: opts, else: Keyword.put_new(opts, :entities, %{})

    Enum.map_join(parts(text, opts), fn
      {:html, html} -> html
      {:ref, ref, _i} -> ref
      {:ticket_ref, id, true, _i} -> "<code>" <> id <> "</code>"
      {:ticket_ref, id, false, _i} -> id
      {:ticket_ref, _id, {:link, _, anchor}, _i} -> anchor
      {:entity, _kind, _key, label, _i} when from == :unknown -> escape(label)
      {:entity, kind, key, label, _i} -> page_html(page_path(kind, key), label, from)
      {:uuid_ref, _id, html, _i} -> html
      {:pull_ref, key, form, label, _i} -> pull_html(key, form, label)
      {:card_ref, ref, _form, _i} -> ref
      {:commit_ref, key, form, html, _i} -> commit_html(key, form, html)
      {:build_ref, _version, _label, html, _i} -> html
      {:outside_ref, _key, _form, _label, html, _i} -> html
    end)
  end

  @doc "`to_html/2` of words inside a line: with one paragraph, what stands in it."
  @spec line_html(String.t(), keyword()) :: String.t()
  def line_html(text, opts) do
    html = text |> to_html([evidence: false] ++ opts) |> String.trim()

    case Regex.run(~r"\A<p>(.*)</p>\z"s, html) do
      [_all, line] -> if String.contains?(line, "<p>"), do: html, else: line
      nil -> html
    end
  end

  @doc "The path of the page that an entity part names."
  @spec page_path(entity_kind(), String.t()) :: String.t()
  def page_path(:page, href), do: href
  def page_path(kind, key), do: Ontic.Tools.Render.path(kind, key)

  defp page_html(path, label, from) do
    words = if label == path, do: PageLinks.words(path), else: label

    case PageLinks.place(path, from) do
      {:ok, "/files/a/" <> _ = href} ->
        ~s(<a href="#{href}" target="_blank">#{escape(words)}</a>)

      {:ok, href} ->
        if PageLinks.at?(href),
          do: escape(words) <> aside("this thread"),
          else:
            ~s(<a href="#{escape(href)}" data-phx-link="redirect" data-phx-link-state="push">) <>
              escape(words) <> "</a>"

      _nowhere ->
        escape(words) <> aside(@nowhere)
    end
  end

  @doc "Quiet words behind a link that leads nowhere, or to where the reader is."
  @spec aside(String.t()) :: String.t()
  def aside(words), do: ~s( <span class="md-aside">#{escape(words)}</span>)

  @doc "What stands behind the words of a link to a page that nobody gets to from here."
  @spec nowhere() :: String.t()
  def nowhere, do: @nowhere

  @doc """
  `text` for a line with no room for Markdown: the words of its links, with no bold, code, list
  or heading marks and no citations.
  """
  @spec plain(String.t()) :: String.t()
  def plain(text) do
    text
    |> copy_text()
    |> String.replace(
      ~r/!?\[([^\[\]\n]{0,400}+)\]\([^()\s]{0,800}+(?:[ \t]+"[^"\n]{0,200}+")?\)/,
      "\\1"
    )
    |> String.replace(~r/\*\*|`|^\s*(?:[-*>]|#+)\s+/m, "")
  end

  @doc """
  A pull request that the page does not know: the words of a link lead to its page on GitHub,
  and a number stays as it was written unless its repo stands beside it.
  """
  @spec pull_html(PullLinks.key(), pull_form(), String.t()) :: String.t()
  def pull_html(key, form, label) do
    text = if form == :code, do: "<code>#{escape(label)}</code>", else: escape(label)

    case PullLinks.github(key) do
      nil ->
        text

      href ->
        text = if form == :address, do: href, else: text
        links_out(~s(<a href="#{href}" target="_blank" rel="noopener noreferrer">#{text}</a>))
    end
  end

  @doc """
  A commit as a link to its page on GitHub, with its first line as the title where `commit` says
  it. One that the page does not know reads as `html`, as it was written, unless its repo stands
  beside it.
  """
  @spec commit_html(CommitLinks.key(), :text | :code, String.t(), CommitLinks.commit() | nil) ::
          String.t()
  def commit_html(key, form, html, commit \\ nil) do
    case if(commit, do: commit.href, else: CommitLinks.github(key)) do
      nil ->
        html

      href ->
        shown = written(form, CommitLinks.short(key))
        title = if commit, do: ~s( title="#{escape(commit.name)}"), else: ""

        links_out(
          ~s(<a href="#{href}" target="_blank" rel="noopener noreferrer"#{title}>#{shown}</a>)
        )
    end
  end

  defp written(:code, label), do: "<code>#{escape(label)}</code>"
  defp written(_text, label) when is_binary(label), do: escape(label)

  # What may be a commit or a build, with the HTML it has when it is none: a long hash is an id.
  defp written(entities, opts) when is_list(opts) do
    id = sheet_prefix(Keyword.fetch!(opts, :id), "")

    for {entity, i} <- Enum.with_index(entities) do
      case entity do
        {{:outside, {form, url}}, key, label} ->
          {{:outside, form, web_link(url, label)}, key, label}

        {{kind, form}, key, label} when kind in [:commit, :build, :outside] ->
          {html, _none} =
            form
            |> written(label)
            |> references(%{
              id: "#{id}-w#{i}",
              sheet: opts[:ref_sheet],
              files: [],
              prefixes: [],
              uuids: nil
            })

          {{kind, form, html}, key, label}

        _other ->
          entity
      end
    end
  end

  defp web_link(url, label) do
    links_out(
      ~s(<a href="#{escape(url)}" target="_blank" rel="noopener noreferrer">#{escape(label)}</a>)
    )
  end

  # Rewrites the inline nodes: a text node with tokens becomes raw HTML
  # with a slot per token, a link to a refused scheme becomes its text, and
  # an image becomes a link. Code keeps its literal. With a vocabulary, an
  # entity becomes a slot too (`parts/2`).
  defp walk(doc, markers, entities, seen) do
    ctx = %{markers: markers, vocab: entities || %{}, scan?: entities != nil}
    acc = %{refs: [], entities: [], files: [], n: 0, seen: seen}
    {doc, acc} = node(doc, ctx, acc)
    last_first = &Enum.reverse/1

    {doc,
     acc
     |> Map.update!(:refs, last_first)
     |> Map.update!(:entities, last_first)
     |> Map.update!(:files, last_first)}
  end

  defp node(%{nodes: nodes} = node, ctx, acc) do
    {nodes, acc} = Enum.flat_map_reduce(nodes, acc, &inline(&1, ctx, &2))
    {%{node | nodes: nodes}, acc}
  end

  defp node(node, _ctx, acc), do: {node, acc}

  defp inline(%MDEx.Heading{} = heading, ctx, acc) do
    {heading, acc} = node(heading, %{ctx | scan?: false}, acc)
    {[heading], acc}
  end

  defp inline(%MDEx.Text{literal: text} = node, ctx, acc) do
    chips? = ctx.markers != nil and Regex.match?(ctx.markers.token, text)

    cond do
      chips? -> slots(text, ctx, acc)
      ctx.scan? -> bare_nodes(node, ctx, acc)
      true -> {[node], acc}
    end
  end

  # A bold run or inline code that is exactly a slug links any slug, a
  # one-word one included; the first mention only.
  defp inline(%MDEx.Strong{nodes: [%MDEx.Text{literal: slug}]} = strong, ctx, acc) do
    case vocab_slot(slug, ctx, acc, fn _slug -> true end) do
      {:ok, raw, acc} -> {[raw], acc}
      :error -> default_inline(strong, ctx, acc)
    end
  end

  defp inline(%MDEx.Code{literal: slug} = code, ctx, acc) do
    with :error <- vocab_slot(slug, ctx, acc, fn _slug -> true end),
         :error <- pull_code(slug, ctx, acc),
         :error <- ref_code(slug, ctx, acc) do
      {[code], acc}
    else
      {:ok, raw, acc} -> {[raw], acc}
    end
  end

  # A chip is a link, so a marker in a link's text stays text: no nested <a>.
  # A link to one of Ontic's own pages becomes an entity slot instead.
  # One to a ticket's page becomes its ticket part, as a labeled GitHub link of it does.
  defp inline(%MDEx.Link{url: url} = link, ctx, acc) do
    case page_part(url) || page_ticket(url) ||
           (ctx.scan? && (internal(url) || page_pull(url) || page_outside(url))) do
      {:part, name} ->
        text = link.nodes |> text_of_nodes() |> literal(ctx.markers) |> escape()
        {[%MDEx.Raw{literal: ~s(<span class="ontic-ink-#{name}">#{text}</span>)}], acc}

      {:pull, key} ->
        label = link.nodes |> text_of_nodes() |> literal(ctx.markers) |> String.trim()
        form = if label in ["", url], do: :address, else: :link
        {raw, acc} = pull_slot(key, form, if(form == :link, do: label, else: key), acc)
        {[raw], acc}

      {:outside, key} ->
        label = link.nodes |> text_of_nodes() |> literal(ctx.markers) |> String.trim()
        form = if label in ["", url], do: :address, else: :link
        label = if label == "", do: url, else: label
        {raw, acc} = entity_slot({:outside, {form, url}}, key, label, acc)
        {[raw], acc}

      {kind, key} ->
        label = link.nodes |> text_of_nodes() |> literal(ctx.markers) |> String.trim()
        {raw, acc} = entity_slot(kind, key, if(label == "", do: key, else: label), acc)
        {[raw], acc}

      _other ->
        cond do
          safe?(url) ->
            {link, acc} = node(link, %{ctx | markers: nil, scan?: false}, acc)
            {[link], acc}

          path = linked_path(url) ->
            words = link.nodes |> text_of_nodes() |> literal(ctx.markers) |> String.trim()
            file_slot(path, words, acc)

          true ->
            {nodes, acc} =
              Enum.flat_map_reduce(link.nodes, acc, &inline(&1, %{ctx | scan?: false}, &2))

            {nodes ++ beside(link, ctx), acc}
        end
    end
  end

  defp inline(%MDEx.Image{url: url, title: title, nodes: nodes}, ctx, acc),
    do: inline(%MDEx.Link{url: url, title: title, nodes: nodes}, ctx, acc)

  defp inline(other, ctx, acc), do: default_inline(other, ctx, acc)

  # A page Ontic does not have reads as its words and says so, and nobody looks for a link
  # that is not there.
  defp beside(%{url: url} = link, %{scan?: true}) do
    if PageLinks.like_a_page?(url) and text_of_nodes(link.nodes) != url,
      do: [%MDEx.Raw{literal: aside(@nowhere)}],
      else: []
  end

  defp beside(_link, _ctx), do: []

  # A link to a file on disk keeps the agent's words and opens the file's reference.
  defp file_slot(path, words, acc) do
    raw = %MDEx.Raw{literal: ~s(<span class="ontic-file-#{length(acc.files)}"></span>)}
    {[raw], %{acc | files: [{path, words} | acc.files]}}
  end

  defp page_part("#" <> name), do: if(name =~ ~r/\Aa\d{1,6}\z/, do: {:part, name})
  defp page_part(_url), do: nil

  defp page_ticket(url), do: if(key = PageLinks.ticket(url), do: {:ticket, key})

  defp page_pull(url), do: if(key = PullLinks.key(url), do: {:pull, key})

  defp page_outside(url), do: if(key = OutsideLinks.key(url), do: {:outside, key})

  defp ref_slot("h-" <> _ = ref, label, acc) do
    form = if {:card, ref} in acc.seen, do: :again, else: :text
    {raw, acc} = entity_slot({:card, form}, ref, label, acc)
    {raw, %{acc | seen: MapSet.put(acc.seen, {:card, ref})}}
  end

  defp ref_slot({:path, path}, _label, acc) do
    {kind, key} = internal(path)
    entity_slot(kind, key, path, acc)
  end

  # An id that a reply named before comes with no more words.
  defp ref_slot({:outside, key}, label, acc) do
    form = if {:outside, key} in acc.seen, do: :again, else: :text
    {raw, acc} = entity_slot({:outside, form}, key, label, acc)
    {raw, %{acc | seen: MapSet.put(acc.seen, {:outside, key})}}
  end

  defp ref_slot({kind, key}, label, acc) when kind in [:commit, :build],
    do: entity_slot({kind, :text}, key, label, acc)

  defp ref_slot(key, label, acc), do: pull_slot(key, :text, label, acc)

  # The number of a pull request that a reply named before comes with no more words.
  defp pull_slot(key, form, label, acc) do
    seen = {:pull, key |> String.split("#") |> List.last()}
    form = if form in [:text, :code] and seen in acc.seen, do: :again, else: form
    {raw, acc} = entity_slot({:pull, form}, key, label, acc)
    {raw, %{acc | seen: MapSet.put(acc.seen, seen)}}
  end

  defp pull_code(code, %{scan?: true}, acc) do
    case PullLinks.scan(code) do
      [{0, size, key}] when size == byte_size(code) ->
        {raw, acc} = pull_slot(key, :code, code, acc)
        {:ok, raw, acc}

      _other_code ->
        :error
    end
  end

  defp pull_code(_code, _ctx, _acc), do: :error

  # A commit, a build or an id of another service that is the whole of inline code.
  defp ref_code(code, %{scan?: true}, acc) do
    case refs_in(code) do
      [{0, size, {kind, key}}] when size == byte_size(code) ->
        {raw, acc} = entity_slot({kind, :code}, key, code, acc)
        {:ok, raw, acc}

      _other_code ->
        :error
    end
  end

  defp ref_code(_code, _ctx, _acc), do: :error

  defp refs_in(text) do
    for {kind, found} <- [
          commit: CommitLinks.scan(text),
          build: BuildLinks.scan(text),
          outside: OutsideLinks.scan(text)
        ],
        {at, size, key} <- found,
        do: {at, size, {kind, key}}
  end

  defp default_inline(other, ctx, acc) do
    {other, acc} = node(other, ctx, acc)
    {[other], acc}
  end

  defp text_of_nodes(nodes) do
    Enum.map_join(nodes, fn
      %{literal: literal} when is_binary(literal) -> literal
      %{nodes: nodes} -> text_of_nodes(nodes)
      _other -> ""
    end)
  end

  # A slug with a dash or a digit links bare; a one-word slug never does.
  defp bare_slug?(slug), do: String.contains?(slug, "-") or slug =~ ~r/\d/

  defp vocab_slot(slug, %{scan?: true, vocab: vocab}, acc, allowed?) do
    with kind when kind in [:project, :agent] <- Map.get(vocab, slug),
         true <- allowed?.(slug),
         false <- MapSet.member?(acc.seen, {kind, slug}) do
      {raw, acc} = entity_slot(kind, slug, slug, acc)
      {:ok, raw, acc}
    else
      _no -> :error
    end
  end

  defp vocab_slot(_slug, _ctx, _acc, _allowed?), do: :error

  defp entity_slot(kind, key, label, acc) do
    raw = %MDEx.Raw{literal: ~s(<span class="ontic-entity-#{acc.n}"></span>)}

    {raw,
     %{
       acc
       | entities: [{kind, key, label} | acc.entities],
         n: acc.n + 1,
         seen: MapSet.put(acc.seen, {kind, key})
     }}
  end

  # Bare slugs in a text node: the node as it was when none links, else
  # text and raw slots around each first mention.
  defp bare_nodes(%MDEx.Text{literal: text} = node, ctx, acc) do
    case bare(text, ctx, acc) do
      {[{:text, _text}], acc} ->
        {[node], acc}

      {pieces, acc} ->
        nodes =
          for piece <- pieces, piece != {:text, ""} do
            case piece do
              {:text, text} -> %MDEx.Text{literal: text}
              {:slot, raw} -> raw
            end
          end

        {nodes, acc}
    end
  end

  # `text` as `{:text, text}` and `{:slot, raw}` pieces: the slugs first, then the pull
  # requests, the decision cards, the commits, the builds and the ids of other services in what
  # is left.
  defp bare(text, ctx, acc) do
    {pieces, acc} = bare_slugs(text, ctx, acc)

    Enum.flat_map_reduce(pieces, acc, fn
      {:text, text}, acc when ctx.scan? -> bare_refs(text, ctx, acc)
      piece, acc -> {[piece], acc}
    end)
  end

  defp bare_refs(text, ctx, acc) do
    {pieces, {at, acc}} =
      (PullLinks.scan(text) ++
         CardLinks.scan(text, ctx.vocab) ++ paths_in(text) ++ refs_in(text))
      |> Enum.sort()
      |> Enum.flat_map_reduce({0, acc}, fn {start, size, key}, {at, acc} ->
        {raw, acc} = ref_slot(key, binary_part(text, start, size), acc)
        {[{:text, binary_part(text, at, start - at)}, {:slot, raw}], {start + size, acc}}
      end)

    {pieces ++ [{:text, binary_part(text, at, byte_size(text) - at)}], acc}
  end

  defp paths_in(text),
    do: for({_at, _size, {:path, path}} = found <- page_paths(text), internal(path), do: found)

  # The scan finds each slug-shaped word by index and looks it up, so it never builds a
  # pattern from the vocabulary.
  defp bare_slugs(text, %{scan?: true, vocab: vocab} = ctx, acc) when vocab != %{} do
    {pieces, {at, acc}} =
      @slug_word
      |> Regex.scan(text, return: :index)
      |> Enum.flat_map_reduce({0, acc}, fn [{start, len}], {at, acc} ->
        word = binary_part(text, start, len)

        case vocab_slot(word, ctx, acc, &bare_slug?/1) do
          {:ok, raw, acc} ->
            {[{:text, binary_part(text, at, start - at)}, {:slot, raw}], {start + len, acc}}

          :error ->
            {[], {at, acc}}
        end
      end)

    {pieces ++ [{:text, binary_part(text, at, byte_size(text) - at)}], acc}
  end

  defp bare_slugs(text, _ctx, acc), do: {[{:text, text}], acc}

  defp slots(text, ctx, acc) do
    {html, acc} =
      ctx.markers.token
      |> Regex.split(text, include_captures: true)
      |> Enum.flat_map_reduce(acc, fn piece, acc ->
        case Regex.run(ctx.markers.token, piece) do
          [^piece, i] ->
            {[~s(<span class="ontic-chip-#{length(acc.refs)}"></span>)],
             %{acc | refs: [ref(ctx.markers, i) | acc.refs]}}

          _ ->
            {pieces, acc} = bare(piece, ctx, acc)

            {Enum.map(pieces, fn
               {:text, text} -> escape(text)
               {:slot, %MDEx.Raw{literal: raw}} -> raw
             end), acc}
        end
      end)

    {[%MDEx.Raw{literal: IO.iodata_to_binary(html)}], acc}
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  # Only the scheme decides: a valid https URL may hold brackets, braces,
  # pipes or non-ASCII, which URI.new/1 refuses.
  defp safe?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} when is_binary(scheme) -> String.downcase(scheme) in @schemes
      _ -> false
    end
  end

  defp safe?(_url), do: false

  ## While streaming

  # Possessive, since no run of spaces, dashes or cells ever needs to give
  # back what it took: a long line of spaces fails in one pass.
  @delimiter ~r/^\s*+\|?\s*+:?-++:?\s*+(?:\|\s*+:?-++:?\s*+)*+\|?\s*+$/

  # The last line of a streaming prefix is still being written. While it is
  # a table line or blank, the table above it may still grow: the line
  # being written never shows, and the table shows only once its header and
  # a whole delimiter row (a line that ended) have arrived; until then the
  # table is held back whole, so a header never shows as a paragraph of
  # pipes. A prefix ending in other text leaves any table above as written.
  defp hold_table(text) do
    {done, [writing]} = text |> String.split("\n") |> Enum.split(-1)

    if table_line?(writing) or String.trim(writing) == "" do
      {table, rest} = done |> Enum.reverse() |> Enum.split_while(&table_line?/1)
      rest = Enum.reverse(rest)

      case Enum.reverse(table) do
        [] ->
          if table_line?(writing), do: Enum.join(rest, "\n"), else: text

        [_header, delimiter | _rows] = table ->
          if Regex.match?(@delimiter, delimiter),
            do: Enum.join(rest ++ table, "\n"),
            else: Enum.join(rest, "\n")

        [_header] ->
          Enum.join(rest, "\n")
      end
    else
      text
    end
  end

  defp table_line?(line), do: String.starts_with?(String.trim_leading(line), "|")

  ## After the sanitizer

  # The sanitizer writes < and > raw inside attribute values (a title, a
  # class), and text never holds them raw. Escaping them in every quoted
  # value first leaves < and > only as tag delimiters, so the rewrites below
  # can never match inside an attribute or break out of one. Only tags are
  # read: since text holds no raw <, each < opens a tag, which runs to the
  # first > outside its quoted values (a " inside a value is &quot;). Text
  # that holds =" is never touched.
  @tag_open ~r/<[^>"]*(?:"[^"]*"[^>"]*)*>/

  defp quote_attributes(html) do
    Regex.replace(@tag_open, html, fn tag ->
      Regex.replace(~r/="([^"]*)"/, tag, fn all, value ->
        if String.contains?(value, ["<", ">"]),
          do:
            ~s(=") <>
              (value |> String.replace("<", "&lt;") |> String.replace(">", "&gt;")) <> ~s("),
          else: all
      end)
    end)
  end

  ## Code

  @fence ~r/<pre><code(?: class="language-([^"]*)")?>(.*?)<\/code><\/pre>/s
  @show 20
  @long 30

  # Whether a streaming prefix ends inside a fence, read the way the pace
  # reads it (ontic.runtime.session.req.paced_text).
  defp open_fence?(text),
    do:
      MarkdownBlocks.new() |> MarkdownBlocks.advance(text) |> MarkdownBlocks.fence_start() != nil

  # Every fence, the last one drawn as still being written when the prefix
  # ends inside it: an unclosed fence runs to the end of the text, so it is
  # the last code block. Split leaves each match at an odd index.
  defp code_blocks(html, open_fence?) do
    pieces = Regex.split(@fence, html, include_captures: true)
    last = length(pieces) - 2

    pieces
    |> Enum.with_index()
    |> Enum.map_join(fn
      {piece, i} when rem(i, 2) == 1 ->
        [_all, lang, body] = Regex.run(@fence, piece)
        code_block(lang, body, open_fence? and i == last)

      {piece, _i} ->
        piece
    end)
  end

  defp code_block(lang, body, open?) do
    lang = if Regex.match?(~r/\A[A-Za-z0-9_+#.\-]{1,32}\z/, lang), do: lang, else: ""

    lines = body |> String.trim_trailing("\n") |> String.split("\n")
    count = length(lines)
    long? = count > @long
    fold? = long? and not open?

    spans =
      lines
      |> Enum.with_index(1)
      |> Enum.map_join(fn {line, n} ->
        class = if fold? and n > @show, do: "l md-x", else: "l"
        text = if line == "", do: "\n", else: line
        ~s(<span class="#{class}" style="--i:#{indent(line)}">#{text}</span>)
      end)

    more =
      cond do
        not long? -> ""
        open? -> show_all("Show all #{count} lines so far")
        true -> show_all("Show all #{count} lines")
      end

    collapse =
      if long?, do: ~s(<button type="button" data-collapse-code>Collapse</button>), else: ""

    # Shown where the page has terminals (app.css). One still being written is not whole yet.
    run =
      if Ontic.Terminals.Fence.shell?(lang) and not open? do
        now = if at_once?(unescape(body), lang), do: " data-now", else: ""

        ~s(<button type="button" class="md-copy md-ran" data-ran-code></button>) <>
          ~s(<button type="button" class="md-copy md-run" data-run-code="#{lang}"#{now}>) <>
          ~s(<span class="md-run-now">Run in terminal</span><span class="md-run-wait">Paste in terminal</span></button>)
      else
        ""
      end

    lang_class = if lang == "", do: "", else: ~s( class="language-#{lang}")
    marks = if(long?, do: " data-long", else: "") <> if(open?, do: " data-open", else: "")

    ~s(<div class="md-code"#{marks}><div class="md-code-bar layer-sticky"><span>#{lang}</span>#{collapse}#{run}) <>
      ~s(<button type="button" class="md-copy" data-copy-code aria-label="Copy code"><span data-copy-label>Copy</span></button></div>) <>
      ~s(<pre><code#{lang_class}>#{spans}</code></pre>#{more}</div>)
  end

  defp at_once?(text, lang) do
    case Ontic.Terminals.Fence.command(text, lang) do
      {:ok, command} -> Ontic.Terminals.Fence.now?(command)
      :error -> false
    end
  end

  defp show_all(label),
    do: ~s(<button type="button" class="md-code-more" data-show-all>#{label}</button>)

  # Leading spaces, a tab counting 2.
  defp indent(line, n \\ 0)
  defp indent(<<?\s, rest::binary>>, n), do: indent(rest, n + 1)
  defp indent(<<?\t, rest::binary>>, n), do: indent(rest, n + 2)
  defp indent(_line, n), do: n

  ## Tables

  @table ~r/<table>(.*?)<\/table>/s
  @row ~r/<tr>(.*?)<\/tr>/s
  @cell ~r/<(t[hd])([^>]*)>(.*?)<\/t[hd]>/s

  defp tables(html), do: Regex.replace(@table, html, fn _all, body -> table(body) end)

  defp table(body) do
    case Regex.scan(@row, body) |> Enum.map(fn [_, row] -> Regex.scan(@cell, row) end) do
      [head | data] -> table(head, data)
      [] -> ~s(<div class="md-table"><table>#{body}</table></div>)
    end
  end

  defp table(head, data) do
    labels = Enum.map(head, fn [_, _tag, _attrs, inner] -> text_of(inner) end)
    n = length(labels)

    short =
      for {label, i} <- Enum.with_index(labels), into: MapSet.new() do
        cells =
          Enum.map(data, &(&1 |> Enum.at(i, [nil, nil, nil, ""]) |> List.last() |> text_of()))

        if String.length(label) <= 12 and Enum.all?(cells, &(String.length(&1) <= 18)),
          do: i,
          else: nil
      end

    rows_html =
      data
      |> Enum.map_join(fn cells ->
        "<tr>" <>
          (cells
           |> Enum.with_index()
           |> Enum.map_join(fn {[_, tag, attrs, inner], i} ->
             extra =
               if i == 0,
                 do: "",
                 else:
                   ~s( data-label="#{escape(Enum.at(labels, i, ""))}") <>
                     if(MapSet.member?(short, i), do: " data-short", else: "")

             "<#{tag}#{attrs}#{extra}>#{inner}</#{tag}>"
           end)) <> "</tr>"
      end)

    head_html =
      "<thead><tr>" <>
        Enum.map_join(head, fn [_, tag, attrs, inner] -> "<#{tag}#{attrs}>#{inner}</#{tag}>" end) <>
        "</tr></thead>"

    ~s(<div class="md-table"><table class="cols-#{n}">#{head_html}<tbody>#{rows_html}</tbody></table></div>)
  end

  defp text_of(html), do: html |> String.replace(~r/<[^>]*>/, "") |> unescape() |> String.trim()

  defp unescape(text),
    do:
      text
      |> String.replace("&lt;", "<")
      |> String.replace("&gt;", ">")
      |> String.replace("&quot;", ~s("))
      |> String.replace("&#x27;", "'")
      |> String.replace("&#39;", "'")
      |> String.replace("&amp;", "&")

  ## Links out

  @web_link ~r/<a href="(https?:[^"]+)"([^>]*)>(.*?)<\/a>/is
  @out ~s(<span class="hero-arrow-top-right-on-square-micro md-url-icon" aria-hidden="true"></span>)

  # Every link to the web wears the mark of a link that leaves Ontic, and its CSS
  # shows the address on hover and focus. A bare URL also reads short.
  defp links_out(html) do
    Regex.replace(@web_link, html, fn _all, href, attrs, text ->
      if text == href do
        short = href |> unescape() |> Ontic.Activity.short_url()

        shown =
          short
          |> String.split("/")
          |> Enum.map_join("/<wbr>", &escape/1)

        ~s(<a href="#{href}"#{attrs} class="md-url">#{shown}#{@out}</a>)
      else
        ~s(<a href="#{href}"#{attrs}>#{text}#{@out}</a>)
      end
    end)
  end

  ## References

  @uuid ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @hex ~r/\A[0-9a-fA-F]{12,}\z/
  @path ~r"\A(?:~|\.{1,2})?/?[\w.@+\-]+(?:/[\w.@+\-]+)+(?::\d+(?:-\d+)?)?\z"
  @rooted ~r{^(?:~|\.\.?)?/}
  # One segment reads as a path after a tilde, a dot or two dots and a
  # slash, or as a top-level folder, so a slash command such as /ship
  # stays code.
  @near ~r"\A(?:~|\.{1,2})/[\w.@+\-]+(?::\d+(?:-\d+)?)?\z"
  @top ~r"\A/(?:Applications|Library|System|Users|Volumes|etc|home|opt|private|tmp|usr|var)/?\z"
  @line_suffix ~r/:\d+(?:-\d+)?\z/
  @word ~r/(?<![A-Za-z0-9_+=\-.\/])([A-Za-z0-9_+=\-]{12,})(?![A-Za-z0-9_+=\-\/]|\.[A-Za-z0-9])/
  @whole 24
  @blocks ~w(p h1 h2 h3 h4 h5 h6)

  @doc "Whether `text` is an opaque token (a hash, an id, a cursor) the page middle-cuts."
  @spec opaque?(String.t()) :: boolean()
  def opaque?(text) do
    cond do
      Regex.match?(~r/^[0-9a-fA-F]{32,}$/, text) -> true
      not Regex.match?(~r/^[A-Za-z0-9_+=\-]{40,}$/, text) -> false
      true -> length(Regex.scan(~r/\d/, text)) >= 3 and text =~ ~r/[a-z]/ and text =~ ~r/[A-Z]/
    end
  end

  @doc """
  What a reference is: `:id` for a UUID, 12 or more hex digits holding a
  digit and a letter, or an opaque token; `:path` for a file path (two or
  more segments, rooted at /, at a tilde, a dot or two dots and a slash, or
  ending in a file name with an extension; one segment rooted at a tilde, a
  dot or two dots and a slash; or a top-level folder such as /tmp or
  /Users), with an optional :line or :line-line; `:code` for anything
  else.
  """
  @spec ref_kind(String.t()) :: :id | :path | :code
  def ref_kind(text) do
    cond do
      id?(text) -> :id
      path?(text) -> :path
      true -> :code
    end
  end

  defp id?(text) do
    Regex.match?(@uuid, text) or
      (Regex.match?(@hex, text) and text =~ ~r/\d/ and text =~ ~r/[a-fA-F]/) or
      opaque?(text)
  end

  defp path?(text) do
    Regex.match?(@near, text) or Regex.match?(@top, text) or
      (Regex.match?(@path, text) and not String.contains?(text, "://") and
         (Regex.match?(@rooted, text) or
            text |> String.replace(@line_suffix, "") |> Path.basename() |> String.contains?(".")))
  end

  @doc ~s(An id cut to its first and last four characters, dashes dropped: "0f3a…9c21".)
  @spec cut(String.t()) :: String.t()
  def cut(id) do
    bare = String.replace(id, "-", "")
    String.slice(bare, 0, 4) <> "…" <> String.slice(bare, -4, 4)
  end

  @doc """
  How a path reads in prose, given the other paths of its reply: whole at
  24 characters or fewer, else its file name and line, with its parent
  folder when another path in the reply has the same file name. A name
  still past 24 characters is cut in the middle (`cut_name/1`).
  """
  @spec short_path(String.t(), [String.t()]) :: String.t()
  def short_path(path, paths \\ []) do
    if String.length(path) <= @whole do
      path
    else
      file = file_of(path)

      shared? =
        paths
        |> Enum.map(&String.replace(&1, @line_suffix, ""))
        |> Enum.uniq()
        |> Enum.count(&(file_of(&1) == file))
        |> Kernel.>(1)

      parts = path |> String.split("/") |> Enum.reject(&(&1 == ""))

      if shared? and length(parts) > 1,
        do: parts |> Enum.take(-2) |> Enum.join("/"),
        else: List.last(parts)
    end
  end

  defp file_of(path), do: path |> String.replace(@line_suffix, "") |> Path.basename()

  @doc """
  A name past 24 characters cut in the middle to 24, keeping its last word
  with its extension and line: "202612071200…_tokens.exs". A reference is a
  button, which cannot wrap like words, so it never grows past one line.
  """
  @spec cut_name(String.t()) :: String.t()
  def cut_name(name) do
    if String.length(name) <= @whole do
      name
    else
      [ending] = Regex.run(~r/(?:\.[A-Za-z0-9]+)?(?::\d+(?:-\d+)?)?\z/, name)
      stem = String.slice(name, 0, String.length(name) - String.length(ending))
      word = List.first(Regex.run(~r{[_\-/.][^_\-/.]*\z}, stem) || [""])

      tail =
        if word != "" and String.length(word <> ending) <= 16,
          do: word <> ending,
          else: String.slice(name, -12, 12)

      String.slice(name, 0, @whole - 1 - String.length(tail)) <> "…" <> tail
    end
  end

  # A path in the text, with all it could go on with. What it holds decides `bare_path/1`.
  @bare_word ~r"(?<![\w.@+\-/~:%#?=*$}\x80-\xff])[\w.@+\-~]*+/[\w.@+\-/~:]++(?![%#?=*{\x80-\xff])"
  @extension_end ~r/\.[A-Za-z][A-Za-z0-9]{0,9}(?::\d+(?:-\d+)?)?\z/
  # A first folder with a dot in it is the name of a host, such as github.com/acme/x.ex.
  @host ~r"\A[^./][^/]*\.[^/]*/"

  # The paths in `text`, as {start, length}.
  defp bare_paths(text) do
    if String.contains?(text, "/") do
      for [{at, size}] <- Regex.scan(@bare_word, text, return: :index),
          path = bare_path(binary_part(text, at, size)),
          do: {at, byte_size(path)}
    else
      []
    end
  end

  # The path that `word` starts with, less the mark that ends its sentence and a column
  # behind its line, or nil. In a sentence a word with a slash is a path only when it ends in
  # a file name or starts at a place on disk, so and/or and a page's address stay words.
  defp bare_path(word) do
    word = Regex.replace(~r/[.:\-]+\z/, word, "")
    path = Regex.replace(~r/(:\d+):\d+\z/, word, "\\1")

    if path?(path) and on_disk?(path), do: path
  end

  defp on_disk?("/" <> _ = path), do: not PageLinks.like_a_page?(path)
  defp on_disk?("~" <> _), do: true
  defp on_disk?("./" <> _), do: true
  defp on_disk?("../" <> _), do: true
  defp on_disk?(path), do: Regex.match?(@extension_end, path) and not Regex.match?(@host, path)

  # The file that a link leads to, with its line as a reference has it, or nil for a page or
  # anything else. A name with no folder can be a host, so it is none.
  defp linked_path(url) when is_binary(url) do
    url = Regex.replace(~r{\Afile://(?:localhost)?(?=/)}i, url, "")
    [path | lines] = String.split(url, "#", parts: 2)
    path = decoded(path) <> line(lines)
    bare = Regex.replace(@line_suffix, path, "")

    if String.contains?(bare, "/") and String.printable?(bare) and
         not String.contains?(bare, [":", "?", "\n"]) and
         not String.starts_with?(bare, "//") and not PageLinks.like_a_page?(bare) and
         not Regex.match?(@host, bare) and Path.basename(bare) != "",
       do: path
  end

  defp linked_path(_url), do: nil

  defp decoded(path) do
    URI.decode(path)
  rescue
    ArgumentError -> path
  end

  defp line([anchor]) do
    case Regex.run(~r/\AL(\d+)(?:-L?(\d+))?\z/, anchor, capture: :all_but_first) do
      [from, to] -> ":#{from}-#{to}"
      [from] -> ":#{from}"
      nil -> ""
    end
  end

  defp line([]), do: ""

  # Inline code outside fences and links that is a path or an id becomes a
  # reference, and bare ids and paths in text do too; the rest of the inline code
  # gets a break after each / . _ and ::. A path's sheet goes after the
  # block it sits in (after a paragraph or heading, at the end of a list
  # item, or after a table's box), since a paragraph cannot hold it, and
  # follows its reference on the desk. `files` are the links to files, by their slot.
  # Answers the HTML and, when `links?`, each UUID's shortened reference by
  # its slot: a UUID reads as a slot the page draws as a chip for a thread
  # or session it knows, and as that reference for one it does not.
  defp references(html, opts) do
    pieces = String.split(html, ~r/(<[^>]+>)/, include_captures: true)
    state = Map.merge(opts, %{paths: paths(html), n: 0, pre: 0, a: 0, table: false, pending: []})

    {html, st} = walk(pieces, state, [])
    {IO.iodata_to_binary(html), Enum.reverse(st.uuids || [])}
  end

  # Every path that the reply names outside its fences and links.
  defp paths(html) do
    html = Regex.replace(~r"<(pre|a)\b.*?</\1>"s, html, " ")

    codes =
      for [_, code] <- Regex.scan(~r{<code>([^<]*)</code>}, html),
          text = unescape(code),
          ref_kind(text) == :path,
          do: text

    html = Regex.replace(~r{<code>[^<]*</code>|<[^>]*>}, html, " ")
    codes ++ for {at, size} <- bare_paths(html), do: binary_part(html, at, size)
  end

  defp walk([~s(<span class="ontic-file-) <> i, "", "</span>" | rest], st, acc) do
    {i, _tag} = Integer.parse(i)
    {path, words} = Enum.at(st.files, i)
    {html, st} = linked_ref(path, words, st)
    walk(rest, st, [html | acc])
  end

  defp walk(["<code>", code, "</code>" | rest], %{pre: 0, a: 0} = st, acc) do
    text = unescape(code)

    case ref_kind(text) do
      :path ->
        {html, st} = path_ref(text, st)
        walk(rest, st, [html | acc])

      :id ->
        {html, st} = id_reference(text, st)
        walk(rest, st, [html | acc])

      :code ->
        html =
          cond do
            Regex.match?(@ticket_code, text) -> ticket_slot(text, true)
            worded?(text, st.prefixes) -> ticket_slot(text, true)
            String.length(text) > @whole -> [~s(<code class="md-wrap">), wbr(code), "</code>"]
            true -> ["<code>", code, "</code>"]
          end

        walk(rest, st, [html | acc])
    end
  end

  defp walk([<<"<", _::binary>> = tag | rest], st, acc) do
    {before, after_tag, st} = at_tag(tag, st)
    walk(rest, st, [after_tag, tag, before | acc])
  end

  defp walk([text | rest], %{pre: 0, a: 0} = st, acc) do
    {html, {at, st}} =
      text
      |> bare_paths()
      |> Enum.map_reduce({0, st}, fn {start, size}, {at, st} ->
        {words, st} = words(binary_part(text, at, start - at), st)
        {ref, st} = path_ref(binary_part(text, start, size), st)
        {[words, ref], {start + size, st}}
      end)

    {words, st} = words(binary_part(text, at, byte_size(text) - at), st)
    walk(rest, st, [[html, words] | acc])
  end

  defp walk([text | rest], st, acc), do: walk(rest, st, [text | acc])
  defp walk([], st, acc), do: {Enum.reverse([sheets(st.pending) | acc]), st}

  defp words("", st), do: {[], st}

  defp words(text, st) do
    @word
    |> Regex.split(text, include_captures: true)
    |> Enum.with_index()
    |> Enum.map_reduce(st, fn {word, i}, st ->
      if rem(i, 2) == 1 and id?(word),
        do: id_reference(word, st),
        else: {tickets(word, st.prefixes), st}
    end)
  end

  defp id_reference(id, %{uuids: uuids} = st) when is_list(uuids) do
    {html, st} = reference(id, cut(id), :id, st)

    if Regex.match?(@uuid, id) do
      slot = ~s(<span class="ontic-uuid-#{length(uuids)}"></span>)
      {slot, %{st | uuids: [{id, html} | uuids]}}
    else
      {html, st}
    end
  end

  defp id_reference(id, st), do: reference(id, cut(id), :id, st)

  # A ticket id becomes a slot, a span only this module writes, which
  # split/2 answers as a :ticket_ref part. Text never holds a raw <, so
  # agent text cannot forge one.
  defp tickets(text, prefixes) do
    Regex.replace(@any_ticket, text, fn
      id, _ticket, "" -> ticket_slot(id, false)
      id, "", prefix -> if prefix in prefixes, do: ticket_slot(id, false), else: id
    end)
  end

  defp worded?(text, prefixes) do
    case Regex.run(@worded, text) do
      [^text, prefix] -> prefix in prefixes
      _other -> false
    end
  end

  defp ticket_slot(id, true), do: ~s(<span class="ontic-ticket-code" data-ticket="#{id}"></span>)
  defp ticket_slot(id, false), do: ~s(<span class="ontic-ticket" data-ticket="#{id}"></span>)

  # What goes before and after a tag: the pending sheets, once the block
  # that holds their references closes. Fences and links are tracked so
  # nothing inside them becomes a reference.
  defp at_tag(tag, st) do
    case Regex.run(~r{\A<(/?)([a-z0-9]+)}, tag) do
      [_, "", name] when name in ["pre", "a"] ->
        {[], [], Map.update!(st, String.to_existing_atom(name), &(&1 + 1))}

      [_, "/", name] when name in ["pre", "a"] ->
        {[], [], Map.update!(st, String.to_existing_atom(name), &max(&1 - 1, 0))}

      [_, "", "table"] ->
        {[], [], %{st | table: true}}

      [_, "/", "table"] ->
        {[], [], %{st | table: :closing}}

      [_, "/", "div"] when st.table == :closing ->
        {[], sheets(st.pending), %{st | table: false, pending: []}}

      [_, "/", name] when name in @blocks and st.table == false ->
        {[], sheets(st.pending), %{st | pending: []}}

      [_, "/", "li"] when st.table == false ->
        {sheets(st.pending), [], %{st | pending: []}}

      _other ->
        {[], [], st}
    end
  end

  defp path_ref(path, st), do: reference(path, short_path(path, st.paths), :path, st)

  # The words of a link stay as the agent wrote them, unless they are a path themselves.
  defp linked_ref(path, "", st), do: path_ref(path, st)

  defp linked_ref(path, words, st) do
    shown = if path?(words), do: words |> short_path(st.paths) |> cut_name(), else: words
    reference(path, shown, :words, st)
  end

  defp reference(value, shown, kind, %{sheet: sheet} = st) when is_binary(sheet) do
    ref = "#{st.id}-ref-#{st.n}"
    label = if kind == :words, do: shown, else: cut_name(shown)

    path =
      case kind do
        :path -> path_data(value)
        :words -> " data-ref-path"
        :id -> ""
      end

    html =
      ~s(<button type="button" id="#{ref}" class="#{ref_class(kind)}" aria-haspopup="dialog" ) <>
        ~s(aria-expanded="false" aria-controls="#{sheet}" data-prose-ref="#{escape(value)}"#{path}>) <>
        escape(label) <> "</button>"

    {html, %{st | n: st.n + 1}}
  end

  defp reference(id, _shown, :id, st), do: {id_ref(id), st}

  defp reference(path, shown, kind, st) do
    ref = "#{st.id}-ref-#{st.n}"
    sheet = ref <> "-full"
    label = if kind == :words, do: shown, else: cut_name(shown)
    aria = if label == shown, do: "", else: ~s( aria-label="#{escape(shown)}")

    html =
      ~s(<button type="button" id="#{ref}" class="#{ref_class(kind)}"#{aria} aria-haspopup="dialog" ) <>
        ~s(aria-expanded="false" aria-controls="#{sheet}" phx-click="#{open_js(sheet)}">) <>
        escape(label) <> "</button>"

    {html, %{st | n: st.n + 1, pending: st.pending ++ [{sheet, ref, path}]}}
  end

  defp ref_class(:words), do: "md-ref md-ref-words"
  defp ref_class(_kind), do: "md-ref"

  defp path_data(path) do
    short = cut_name(short_path(path))

    parent =
      if String.length(path) > @whole do
        path |> String.split("/", trim: true) |> Enum.take(-2) |> Enum.join("/") |> cut_name()
      else
        short
      end

    ~s( data-ref-path data-ref-file="#{escape(file_of(path))}" data-ref-short="#{escape(short)}" data-ref-parent="#{escape(parent)}")
  end

  defp id_ref(id) do
    shown = cut(id)

    ~s(<button type="button" class="md-ref md-ref-id" data-copy="#{escape(id)}" aria-label="Copy #{shown}">) <>
      shown <> ~s(<span class="md-tip" data-copy-label aria-live="polite"></span></button>)
  end

  defp open_js(sheet) do
    sheet
    |> OnticWeb.Components.Surfaces.open_sheet()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp sheets([]), do: []

  defp sheets(pending) do
    html =
      Enum.map(pending, fn {sheet, ref, path} ->
        %{id: sheet, ref: ref, path: path}
        |> path_sheet()
        |> Phoenix.HTML.Safe.to_iodata()
      end)

    [~s(<div class="md-sheets">), html, "</div>"]
  end

  defp path_sheet(assigns) do
    ~H"""
    <.sheet
      id={@id}
      trigger={"#" <> @ref}
      anchor={"#" <> @ref}
      align={:start}
      follow
      role="dialog"
      aria-label="Full path"
    >
      <p class="text-caption font-semibold text-graphite">Full path</p>
      <code class="font-mono text-body-sm text-ink wrap-anywhere" phx-no-format>{Phoenix.HTML.raw(wbr(escape(@path)))}</code>
      <div class="flex justify-end">
        <.button intent={:tertiary} size="sm" type="button" data-copy={@path}>
          <.icon name="hero-document-duplicate-micro" class="size-3.5" />
          <span data-copy-label>Copy</span>
        </.button>
      </div>
    </.sheet>
    """
  end

  # A break after each / . _ and ::, in escaped text.
  defp wbr(html), do: Regex.replace(~r{(::|[/._])}, html, "\\1<wbr>")

  ## Evidence

  @heading ~r/\A {0,3}(?:\#{1,6}[ \t]+(.+?)[ \t]*#*[ \t]*|\*\*([^*]+?)\*\*:?|([A-Za-z]+):)[ \t]*\z/
  @any_fence ~r/\A\s*(`{3,}|~{3,})/
  @item ~r/\A {0,3}(?:[-*+]|\d+[.)])[ \t]+(.*)\z/
  @quoted_separator ~r/\A(`[^`]+`)(?:[ \t]+[-–—][ \t]+(.+))?\z/u
  @separator ~r/\A(.+?)[ \t]+[-–—][ \t]+(.+)\z/u

  @doc """
  A reply's Evidence (or References) section, parsed out: the reply without
  the section and the section's items, each `%{ref: ..., what: ...}` from
  a line such as "`lib/x.ex:12` - what it shows" (`what` nil when the
  line has no " - "). The heading is a markdown heading, a bold line or a
  line ending in a colon, outside fences, and no heading follows it. An
  item is a list item, with the indented lines under it, or a line that
  opens with a path, an id or inline code. The first line that is neither
  (a closing question, a paragraph, a fence) ends the section, and it and
  everything after it stay in the reply, after the text before the
  heading. A reply with no such section, or one with no items under it,
  comes back whole with no items.
  """
  @spec evidence(String.t()) :: {String.t(), [%{ref: String.t(), what: String.t() | nil}]}
  def evidence(text) do
    lines = String.split(text, "\n")

    with {h, _fence} when is_integer(h) <- last_heading(lines),
         true <- evidence_heading?(Enum.at(lines, h)),
         {[_ | _] = items, rest} <- section(Enum.drop(lines, h + 1)) do
      before = lines |> Enum.take(h) |> Enum.join("\n") |> String.trim_trailing()
      rest = rest |> Enum.join("\n") |> String.trim()
      {Enum.join(Enum.reject([before, rest], &(&1 == "")), "\n\n"), items}
    else
      _ -> {text, []}
    end
  end

  # Cut only the original source before Evidence. Any prose after its
  # items still shows, but is part of the tail until the message ends.
  defp reply_prose(text, open?) do
    lines = String.split(text, "\n")
    {heading, fence} = last_heading(lines)

    cond do
      is_integer(heading) and evidence_heading?(Enum.at(lines, heading)) ->
        {before, [_heading | after_heading]} = Enum.split(lines, heading)

        case section(after_heading) do
          {[_ | _], rest} -> {source_lines(before), Enum.join(rest, "\n")}
          {[], _rest} when open? -> {source_lines(before), ""}
          {[], _rest} -> {text, nil}
        end

      open? and fence == nil and partial_evidence?(List.last(lines)) ->
        {lines |> Enum.drop(-1) |> source_lines(), ""}

      true ->
        {text, nil}
    end
  end

  defp source_lines(lines), do: Enum.map_join(lines, &(&1 <> "\n"))

  defp join_prose(text, nil), do: text

  defp join_prose(text, footer) do
    [String.trim_trailing(text), String.trim(footer)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp partial_evidence?(line) do
    case Regex.run(~r/\A {0,3}(?:\#{1,6}[ \t]+|\*\*)([a-z]+)\z/i, line) do
      [_, prefix] ->
        Enum.any?(~w(evidence references), &String.starts_with?(&1, String.downcase(prefix)))

      nil ->
        false
    end
  end

  defp last_heading(lines) do
    lines
    |> Enum.with_index()
    |> Enum.reduce({nil, nil}, fn {line, i}, {last, fence} ->
      next = render_fence(line, fence)

      if fence == nil and next == nil and Regex.match?(@heading, line) and
           not Regex.match?(@item, line),
         do: {i, nil},
         else: {last, next}
    end)
  end

  defp evidence_heading?(line) do
    [_ | titles] = Regex.run(@heading, line)
    title = titles |> Enum.find("", &(&1 != "")) |> String.trim() |> String.trim_trailing(":")
    String.downcase(title) in ["evidence", "references"]
  end

  # The section's items and the lines after them, from the first line that
  # is no item: neither a list item, a line indented under one nor a line
  # that opens with a reference. A fence, indented or not, ends it too.
  defp section(lines, items \\ [])

  defp section([], items), do: {done(items), []}

  defp section([line | rest] = lines, items) do
    cond do
      String.trim(line) == "" ->
        section(rest, items)

      Regex.match?(@any_fence, line) ->
        {done(items), lines}

      match = Regex.run(@item, line) ->
        section(rest, [List.last(match) | items])

      items != [] and String.starts_with?(line, [" ", "\t"]) ->
        section(rest, [hd(items) <> " " <> String.trim(line) | tl(items)])

      ref_line?(line) ->
        section(rest, [String.trim(line) | items])

      true ->
        {done(items), lines}
    end
  end

  defp done(items),
    do:
      items
      |> Enum.reverse()
      |> Enum.map(&item/1)
      |> Enum.filter(&Regex.match?(~r/[\p{L}\p{N}]/u, &1.ref))

  defp ref_line?(line) do
    line = String.trim(line)
    ref = item(line).ref

    String.starts_with?(line, ["`", "[[f-"]) or ref_kind(ref) != :code or
      Regex.match?(
        ~r{^(?:https?://\S+|\[[^\]]+\]\((?:https?://|file://|/)[^\n]+\)|[\w.-]+\.\w+(?::\d+(?:-\d+)?)?)$}iu,
        ref
      )
  end

  defp item(line) do
    line = line |> String.replace(~r/\A\d+\s*·\s*/u, "") |> String.trim()

    case Regex.run(@quoted_separator, line) || Regex.run(@separator, line) do
      [_, ref, what] -> %{ref: bare_ref(ref), what: what |> copy_text() |> String.trim()}
      [_, ref] -> %{ref: bare_ref(ref), what: nil}
      nil -> %{ref: bare_ref(line), what: nil}
    end
  end

  defp bare_ref(ref), do: ref |> String.trim() |> String.trim("`") |> String.trim()

  defp evidence_html([], refs), do: {"", refs}

  defp evidence_html(items, refs) do
    {rows, refs} =
      Enum.map_reduce(items, refs, fn %{ref: ref, what: what}, refs ->
        what_html = if what, do: ~s(<span class="md-ev-what">#{inline(what)}</span>), else: ""
        {body, refs} = evidence_ref(ref, refs)
        {~s(<li>#{what_html}#{body}</li>), refs}
      end)

    html =
      ~s(<details class="md-evidence"><summary>) <>
        ~s(<span class="hero-list-bullet-micro md-ev-glyph" aria-hidden="true"></span>) <>
        ~s(<span>Evidence · #{length(items)}</span>) <>
        ~s(<span class="hero-chevron-right-micro md-ev-chev" aria-hidden="true"></span>) <>
        ~s(</summary><ul class="md-ev-list">#{rows}</ul></details>)

    {html, refs}
  end

  defp evidence_ref(ref, refs) do
    if String.starts_with?(ref, "[[f-") and Regex.match?(@marker, ref) do
      facts = for [_, id] <- Regex.scan(@marker, ref), uniq: true, do: id

      chips =
        Enum.map_join(Enum.with_index(facts, length(refs)), " ", fn {_, i} ->
          ~s(<span class="ontic-chip-#{i}"></span>)
        end)

      {chips, refs ++ facts}
    else
      shown = if ref_kind(ref) == :id, do: cut(ref), else: ref

      html =
        ~s(<span class="md-ev-ref">#{wbr(escape(shown))}</span>) <>
          ~s(<button type="button" class="md-ev-copy" data-copy="#{escape(ref)}" aria-label="Copy #{escape(shown)}">) <>
          ~s(<span class="hero-document-duplicate-micro" aria-hidden="true"></span>) <>
          ~s(<span class="md-tip" data-copy-label aria-live="polite"></span></button>)

      {html, refs}
    end
  end

  # What an evidence item shows: its text with inline code as code, bold
  # marks dropped. Code past 24 characters breaks after each / . _ and ::,
  # as in the prose; shorter it moves to the next line whole.
  defp inline(what) do
    what
    |> String.replace("**", "")
    |> String.split(~r/(`[^`]+`)/, include_captures: true)
    |> Enum.map_join(fn
      "`" <> _ = code -> code |> String.trim("`") |> inline_code()
      text -> escape(text)
    end)
  end

  defp inline_code(code) do
    if String.length(code) > @whole,
      do: ~s(<code class="md-wrap">) <> wbr(escape(code)) <> "</code>",
      else: "<code>" <> escape(code) <> "</code>"
  end

  # A chip or reference that shares its line with no words may take a taller tap on the
  # phone than one inside a sentence (.md-alone in app.css).
  defp alone(html), do: Regex.replace(@alone, html, ~S(<\1\2 class="md-alone">))

  defp split(html, refs, entities, uuids) do
    entities = List.to_tuple(entities)
    uuids = List.to_tuple(uuids)

    {parts, _tickets} =
      @slot
      |> Regex.split(html, include_captures: true, trim: true)
      |> Enum.map_reduce(0, fn piece, n ->
        case Regex.run(@slot, piece) do
          [^piece, i] ->
            i = String.to_integer(i)
            {{:ref, Enum.at(refs, i), i}, n}

          [^piece, "", i] ->
            i = String.to_integer(i)

            case elem(entities, i) do
              {:ticket, {_page, id} = key, label} ->
                label = if label == key, do: id, else: label
                {{:ticket_ref, key, {:link, label, escape(label)}, n}, n + 1}

              {{:pull, form}, key, label} ->
                {{:pull_ref, key, form, label, i}, n}

              {{:card, form}, key, _label} ->
                {{:card_ref, key, form, i}, n}

              {{:commit, form, html}, key, _label} ->
                {{:commit_ref, key, form, html, i}, n}

              {{:build, _form, html}, key, label} ->
                {{:build_ref, key, label, html, i}, n}

              {{:outside, form, html}, key, label} ->
                {{:outside_ref, key, form, label, html, i}, n}

              {kind, key, label} ->
                {{:entity, kind, key, label, i}, n}
            end

          [^piece, "", "", i] ->
            i = String.to_integer(i)
            {id, html} = elem(uuids, i)
            {{:uuid_ref, id, html, i}, n}

          [^piece, "", "", "", code, id] ->
            {{:ticket_ref, id, code != "", n}, n + 1}

          [^piece, "", "", "", "", "", repo, id, body] ->
            label = body |> String.replace(~r/<[^>]+>/, "") |> unescape() |> String.trim()
            link = {:link, if(label == "", do: id, else: label), piece}
            {{:ticket_ref, {String.downcase(repo), id}, link, n}, n + 1}

          _ ->
            {{:html, piece}, n}
        end
      end)

    parts
  end
end
