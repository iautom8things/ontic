defmodule Ontic.Composer.Chip do
  @moduledoc """
  One thing riding above the composer's field until the next send
  (ontic.web.threads.req.composer_chips):

    * `:quote` - text the owner picked out of a message, `label` the author's
      name, `body` the quoted text and `meta.by` who wrote it, `:owner` or
      `:agent`, so the chip wears its author's mark. A quote carried to
      another thread keeps the agent's own mark in `meta.mark` (and
      `meta.harness` for a plain thread's), and one Diagnose takes keeps
      the message's reference path in `meta.ref`;
    * `:file` - an attachment other than a picture, `label` its file name and
      `meta` its `Ontic.Attachments.put_file/4` reference;
    * `:diff_line` - lines of a diff, `body` the lines and `meta` holding
      `path`, `from`, `to`, `side` and `sha`;
    * `:element` - an element the owner picked in a widget, `label` the
      widget's title, `body` their comment and `meta` holding the `part`
      reference, the element's `selector`, `name`, `text` and `html`, its
      `rect` and the frame's `viewport`, and the `theme` and `width` it
      showed at (ontic.web.threads.req.widget_comments). Every field comes
      from the widget's own frame, which runs the agent's scripts, so each
      is checked and capped here. One picked on an Ontic page
      (ontic.web.shell.req.page_picker) has that page's title for its label
      and, in place of `part` and `width`, the page's `path`, `fresh` when
      its snapshot is a fresh render, `full` when it holds the whole page,
      and in dev the `source` file and line of the component that drew it;
    * `:output` - the last lines of a terminal, `label` its title, `body` the
      lines and `meta.lines` how many (ontic.terminals.page_output);
    * `:page` - an Ontic page the owner snapped with nothing picked, `label`
      its title and `meta` its `path`, `viewport`, `theme`, `fresh` and
      `full`.

  `new/2` builds one from what the browser sent and refuses what it cannot
  use. A quote longer than `max_quote_bytes/0` is cut at a character.
  """

  alias Ontic.Compat.LegacyOwner

  @enforce_keys [:id, :kind, :label]
  defstruct [:id, :kind, :label, body: nil, meta: %{}]

  @type kind :: :quote | :file | :diff_line | :element | :output | :page
  @type t :: %__MODULE__{
          id: String.t(),
          kind: kind(),
          label: String.t(),
          body: String.t() | nil,
          meta: map()
        }

  @max_quote_bytes 8_192
  @max_label 80
  @output_lines 20

  def max_quote_bytes, do: @max_quote_bytes

  @doc "A chip from string-keyed params, or `:error` when they hold nothing to keep."
  @spec new(String.t() | atom(), map()) :: {:ok, t()} | :error
  def new(kind, params) when kind in ["quote", :quote] do
    with body when is_binary(body) <- params["body"],
         body = cut(String.trim(body), @max_quote_bytes),
         true <- body != "" do
      by = if LegacyOwner.sender(params["by"]) == :owner, do: :owner, else: :agent

      meta =
        Map.reject(
          %{
            by: by,
            mark: mark(params["mark"]),
            harness: harness(params["harness"]),
            ref: ref(params["ref"])
          },
          fn {_key, value} -> value == nil end
        )

      {:ok, chip(:quote, label(params["label"], "Quote"), body, meta)}
    else
      _ -> :error
    end
  end

  def new(kind, params) when kind in ["diff_line", :diff_line] do
    with path when is_binary(path) and path != "" <- params["path"],
         {:ok, from} <- line(params["from"]),
         {:ok, to} <- line(params["to"] || params["from"]),
         body when is_binary(body) <- params["body"] || "" do
      meta = %{
        path: path,
        from: min(from, to),
        to: max(from, to),
        side: if(params["side"] in ["old", :old], do: :old, else: :new),
        sha: params["sha"]
      }

      {:ok,
       chip(:diff_line, label(params["label"], range(meta)), cut(body, @max_quote_bytes), meta)}
    else
      _ -> :error
    end
  end

  def new(kind, params) when kind in ["element", :element] do
    with {:ok, where} <- where(params),
         selector when is_binary(selector) and selector != "" <- params["selector"],
         {:ok, rect} <- box(params["rect"], ~w(x y w h)) do
      meta =
        Map.merge(where, %{
          selector: text(selector, 300),
          name: text(params["name"], 80),
          text: text(params["text"], 280),
          html: text(params["html"], 600),
          rect: rect
        })

      comment = cut(String.trim(text(params["comment"], @max_quote_bytes)), @max_quote_bytes)
      default = if meta[:path], do: "Page", else: "Widget"
      {:ok, chip(:element, label(params["label"], default), comment, meta)}
    else
      _ -> :error
    end
  end

  def new(kind, %{"path" => path} = params) when kind in ["page", :page] and is_binary(path) do
    with {:ok, where} <- where(params),
         do: {:ok, chip(:page, label(params["label"], "Page"), nil, Map.delete(where, :source))}
  end

  # Programs wrote it, so a character that no screen shows is left out. Of too much the end stays.
  def new(kind, %{"body" => body} = params)
      when kind in ["output", :output] and is_binary(body) do
    with true <- String.valid?(body),
         text = body |> String.replace(~r/[^\P{C}\n\t]/u, "") |> String.trim_trailing(),
         lines = text |> String.split("\n") |> Enum.take(-@output_lines),
         body = lines |> Enum.join("\n") |> tail(@max_quote_bytes),
         true <- String.trim(body) != "" do
      meta = %{lines: body |> String.split("\n") |> length()}
      {:ok, chip(:output, label(params["label"], "Terminal"), body, meta)}
    else
      _ -> :error
    end
  end

  def new(_kind, _params), do: :error

  # Where they picked: a page of Ontic's by its path, or a widget by its part.
  defp where(%{"path" => path} = params) do
    with true <- is_binary(path) and String.match?(path, ~r|\A/[^\s\\]{0,299}\z|),
         {:ok, viewport} <- box(params["viewport"], ~w(w h)),
         theme when theme in ["light", "dark"] <- params["theme"] do
      {:ok,
       %{
         path: path,
         viewport: viewport,
         theme: theme,
         fresh: params["fresh"] == true,
         full: params["full"] == true,
         source: source(params["source"])
       }}
    else
      _ -> :error
    end
  end

  defp where(params) do
    with "p-" <> hex = part when byte_size(hex) == 16 <- params["part"],
         true <- String.match?(hex, ~r/\A[0-9a-f]+\z/),
         {:ok, viewport} <- box(params["viewport"], ~w(w h)),
         theme when theme in ["light", "dark"] <- params["theme"],
         width when width in ["desktop", "phone"] <- params["width"] do
      {:ok, %{part: part, viewport: viewport, theme: theme, width: width}}
    else
      _ -> :error
    end
  end

  # A file and line of Ontic's own source, as dev names it.
  defp source(source) when is_binary(source) do
    if String.match?(source, ~r"\A[\w./-]{1,200}\.(?:ex|heex):\d{1,6}\z"), do: source
  end

  defp source(_source), do: nil

  @doc "A file chip for an attachment reference `Ontic.Attachments.put_file/4` returned."
  @spec file(map()) :: t()
  def file(%{id: id, name: name} = ref),
    do: %__MODULE__{id: "file-" <> id, kind: :file, label: name, meta: ref}

  @doc "Where a diff line chip points: `lib/a.ex:3-9`."
  def range(%{path: path, from: from, to: to}) when from == to, do: "#{path}:#{from}"
  def range(%{path: path, from: from, to: to}), do: "#{path}:#{from}-#{to}"

  defp chip(kind, label, body, meta) do
    # The same text quoted twice is one chip.
    <<hash::binary-size(8), _::binary>> = :crypto.hash(:sha256, [body || "", 0, inspect(meta)])
    id = "#{kind}-" <> Base.encode16(hash, case: :lower)
    %__MODULE__{id: id, kind: kind, label: label, body: body, meta: meta}
  end

  defp label(label, default) when is_binary(label) do
    case String.trim(label) do
      "" -> default
      label -> String.slice(label, 0, @max_label)
    end
  end

  defp label(_label, default), do: default

  @tiles ~w(harness template system remote unknown)

  # The browser hands back what the server dumped, so a mark arrives with
  # string keys or as a string.
  defp mark(%{} = pick) do
    case {pick[:shape] || pick["shape"], pick[:hue] || pick["hue"]} do
      {shape, hue} when is_integer(shape) and is_integer(hue) ->
        %{shape: shape, hue: hue, dup: false}

      _other ->
        nil
    end
  end

  defp mark(tile) when is_atom(tile) and tile != nil, do: mark(Atom.to_string(tile))
  defp mark(tile) when tile in @tiles, do: String.to_existing_atom(tile)
  defp mark(_mark), do: nil

  defp harness(harness) when is_atom(harness) and harness != nil,
    do: harness(Atom.to_string(harness))

  defp harness(harness) when is_binary(harness) do
    Enum.find(Ontic.Harness.Models.harnesses(), &(Atom.to_string(&1) == harness))
  end

  defp harness(_harness), do: nil

  defp ref("/" <> _rest = ref) when byte_size(ref) <= 200, do: ref
  defp ref(_ref), do: nil

  @box_keys %{"x" => :x, "y" => :y, "w" => :w, "h" => :h}

  # A box of integers, as the browser measured it; the keys may be strings
  # or atoms, since a restored chip comes back as the server dumped it.
  defp box(%{} = box, keys) do
    pairs = for key <- keys, do: {@box_keys[key], box[key] || box[@box_keys[key]]}

    if Enum.all?(pairs, fn {_key, n} -> is_integer(n) and abs(n) < 100_000 end),
      do: {:ok, Map.new(pairs)},
      else: :error
  end

  defp box(_box, _keys), do: :error

  defp text(value, max) when is_binary(value) do
    if String.valid?(value), do: value |> String.slice(0, max), else: ""
  end

  defp text(_value, _max), do: ""

  defp line(n) when is_integer(n) and n > 0, do: {:ok, n}

  defp line(n) when is_binary(n) do
    case Integer.parse(n) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp line(_n), do: :error

  defp tail(text, max), do: text |> String.reverse() |> cut(max) |> String.reverse()

  # Cuts at a character boundary so a quote never ends in half a character.
  defp cut(text, max) when byte_size(text) <= max, do: text

  defp cut(text, max) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn g, {acc, size} ->
      size = size + byte_size(g)
      if size > max - 3, do: {:halt, {acc, size}}, else: {:cont, {[g | acc], size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> Kernel.<>("…")
  end
end
