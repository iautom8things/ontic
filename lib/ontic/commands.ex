defmodule Ontic.Commands do
  @moduledoc """
  The commands and skills a live session's harness offers, and how a
  leading command in a prompt reaches it. Pure: no process, file or clock.

  Each harness reports its catalog on the wire, and `normalize/1` reads
  any of the four shapes into one entry:

    * Claude's `initialize` reply lists `commands` with `name`,
      `description`, an optional short `menuDescription`, `argumentHint`,
      `aliases` and `builtin`;
    * Codex's `skills/list` lists skills with `name`, `description`,
      `shortDescription` (or `interface.shortDescription`), `path` and
      `enabled`;
    * ACP's `available_commands_update` (Antigravity, Grok) lists `name`,
      `description` and `input.hint`, and Grok adds `_meta.path` and
      `_meta.bareName`.

  An entry keeps its name, aliases (Claude's, and a Grok bare name that
  differs from the qualified one), its argument hint, its path, and one
  description: the short one where the harness gives one, cut to 160
  characters. A catalog (`catalog/2`) drops disabled skills and every
  skill in `config :ontic, :hidden_skills`, puts the agent version's
  pinned skills first in pin order, and names the pins the harness did not
  report (`missing_pinned_skills`). Ontic pins and warns: it cannot make a
  harness load a skill, so a missing pin is reported, never faked.

  `route/3` says how a prompt's leading command goes out: `:slash_text`
  (the text as typed, Claude and ACP dispatch it), `{:skill_input, entry}`
  (Codex: a skill input item beside the `$name` text), `:dollar_text`
  (Codex reads a `$name` mention in the text) or `{:ontic_expand, text}`
  (one of Ontic's own commands, `config :ontic, Ontic.Commands, ontic:`,
  expanded into a plain prompt) or `{:side_chat, question}` for `/btw`,
  which asks a side question in a drawer beside the thread
  (`Ontic.Runtime.SideChat`) and never reaches a harness as a command.
  Ontic blocks no other command: a built-in such as `/clear` goes to the
  harness like any other.
  """

  @description_max 160
  @btw "btw"
  # What a person types in a thread's own field, which the page takes. From
  # anyone else it is text.
  @page ~w(decide remember)
  @hint_max 80
  # A slash name holds no slash, so a path is no command. A dollar name
  # starts with a letter or underscore, so a price is none, and may hold a
  # colon, as a Codex plugin skill (`$google-drive:google-docs`) does.
  @slash ~r/\A\/(?<name>[^\/\s]+)(?:\s+(?<rest>.*))?\z/su
  @dollar ~r/\A\$(?<name>[\p{L}_][\w:-]*)(?:\s+(?<rest>.*))?\z/su

  @type kind :: :builtin | :skill | :command
  @type entry :: %{
          name: String.t(),
          description: String.t(),
          hint: String.t() | nil,
          aliases: [String.t()],
          kind: kind(),
          path: String.t() | nil,
          pinned?: boolean()
        }
  @type catalog :: %{
          commands: [entry()],
          missing_pinned_skills: [String.t()],
          hash: String.t()
        }
  @type route ::
          :prompt
          | :slash_text
          | :dollar_text
          | {:skill_input, entry()}
          | {:ontic_expand, String.t()}
          | {:side_chat, String.t()}

  @doc "One harness command or skill as an entry, or nil for one Ontic cannot read or a disabled skill."
  @spec normalize(map()) :: entry() | nil
  def normalize(%{"name" => name} = raw) when is_binary(name) and name != "" do
    if raw["enabled"] == false do
      nil
    else
      meta = if is_map(raw["_meta"]), do: raw["_meta"], else: %{}

      %{
        name: name,
        description: raw |> description() |> clip(@description_max),
        hint: raw |> hint() |> clip(@hint_max) |> blank_nil(),
        aliases: aliases(name, raw, meta),
        kind: kind(raw, meta),
        path: string(raw["path"]) || string(meta["path"]),
        pinned?: false
      }
    end
  end

  def normalize(_raw), do: nil

  defp description(raw) do
    interface = if is_map(raw["interface"]), do: raw["interface"], else: %{}

    string(raw["menuDescription"]) || string(raw["shortDescription"]) ||
      string(interface["shortDescription"]) || string(raw["description"]) || ""
  end

  defp hint(raw) do
    string(raw["argumentHint"]) ||
      case raw["input"] do
        %{"hint" => hint} -> string(hint)
        _ -> nil
      end
  end

  defp aliases(name, raw, meta) do
    own = for alias <- List.wrap(raw["aliases"]), is_binary(alias) and alias != "", do: alias
    bare = string(meta["bareName"])
    extra = if bare && bare != name, do: [bare], else: []
    Enum.uniq(own ++ extra) -- [name]
  end

  defp kind(%{"builtin" => true}, _meta), do: :builtin

  defp kind(raw, meta),
    do: if(string(raw["path"]) || string(meta["path"]), do: :skill, else: :command)

  defp string(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)
  defp string(_value), do: nil

  defp blank_nil(""), do: nil
  defp blank_nil(value), do: value

  defp clip(nil, _max), do: nil

  defp clip(text, max) do
    text = text |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(text) > max,
      do: String.slice(text, 0, max - 1) <> "…",
      else: text
  end

  @doc """
  The catalog of `raw` entries: normalized, hidden skills and disabled ones
  dropped, pinned skills (`:pins`, the agent version's `skills`) first in
  pin order and the rest by name, with the pins no entry answers to and a
  hash of the list. Options: `:pins`, `:hidden` (default
  `Ontic.Runtime.Launch.hidden_skills/0`).
  """
  @spec catalog([map()], keyword()) :: catalog()
  def catalog(raw, opts \\ []) do
    hidden = Keyword.get_lazy(opts, :hidden, &Ontic.Runtime.Launch.hidden_skills/0)
    pins = opts |> Keyword.get(:pins, []) |> Enum.uniq() |> Kernel.--(hidden)

    entries =
      raw
      |> List.wrap()
      |> Enum.map(&normalize/1)
      |> Enum.reject(&(is_nil(&1) or hidden?(&1, hidden)))
      |> Enum.uniq_by(& &1.name)

    {pinned, rest} =
      Enum.reduce(pins, {[], entries}, fn pin, {pinned, rest} ->
        case Enum.find(rest, &answers?(&1, pin)) do
          nil -> {pinned, rest}
          entry -> {[%{entry | pinned?: true} | pinned], List.delete(rest, entry)}
        end
      end)

    commands = Enum.reverse(pinned) ++ Enum.sort_by(rest, & &1.name)
    missing = Enum.reject(pins, fn pin -> Enum.any?(commands, &answers?(&1, pin)) end)

    %{commands: commands, missing_pinned_skills: missing, hash: hash(commands)}
  end

  defp hidden?(entry, hidden), do: Enum.any?(hidden, &answers?(entry, &1))

  @doc "Whether one of the catalog's `entries` answers to `name`."
  @spec lists?([entry()], String.t()) :: boolean()
  def lists?(entries, name), do: Enum.any?(entries, &answers?(&1, name))

  # A plugin skill reads plugin:name, and Grok qualifies skills by scope.
  defp answers?(entry, name) do
    Enum.any?([entry.name | entry.aliases], fn own ->
      own == name or bare(own) == name
    end)
  end

  defp bare(name), do: name |> String.split(":") |> List.last()

  defp hash(commands) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(commands))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end

  @doc """
  A catalog's entries as a page gets them: each entry without its empty
  fields (no hint, no aliases, no path, not pinned), so Claude's 119
  commands fit in 24 KiB of JSON.
  """
  @spec wire(catalog()) :: [map()]
  def wire(%{commands: commands}) do
    for entry <- commands do
      entry |> Enum.reject(fn {_key, value} -> value in [nil, [], false] end) |> Map.new()
    end
  end

  @doc """
  The leading command of a prompt: `{sigil, name, rest}` for text that
  starts with `/name` or `$name` (leading space aside), else nil. `/decide` and
  `/remember` are the thread page's, so in a prompt they are text.
  """
  @spec parse(String.t() | nil) :: {String.t(), String.t(), String.t()} | nil
  def parse(text) when is_binary(text) do
    text = String.trim_leading(text)

    Enum.find_value([{"/", @slash}, {"$", @dollar}], fn {sigil, regex} ->
      case Regex.named_captures(regex, text) do
        %{"name" => name} when sigil == "/" and name in @page -> nil
        %{"name" => name} = captures -> {sigil, name, captures["rest"] || ""}
        nil -> nil
      end
    end)
  end

  def parse(_text), do: nil

  @doc "Whether a prompt starts with a command or skill."
  @spec command?(String.t() | nil) :: boolean()
  def command?(text), do: parse(text) != nil

  @doc "The name of a prompt's leading command, the one a turn records, or nil."
  @spec name(String.t() | nil) :: String.t() | nil
  def name(text) do
    case parse(text) do
      {_sigil, name, _rest} -> name
      nil -> nil
    end
  end

  @doc """
  How a prompt's text reaches `harness` (nil when the harness does not
  matter, as for the session core), given the session's catalog entries.
  """
  @spec route(String.t() | nil, atom() | nil, [entry()]) :: route()
  def route(text, harness, entries \\ []) do
    case parse(text) do
      nil -> :prompt
      {sigil, name, rest} -> route(sigil, name, rest, harness, entries)
    end
  end

  defp route(sigil, name, rest, harness, entries) do
    cond do
      sigil == "/" and name == @btw ->
        {:side_chat, String.trim(rest)}

      sigil == "/" and ontic(name) != nil ->
        {:ontic_expand, expand(ontic(name), rest)}

      harness == :codex ->
        case Enum.find(entries, &(&1.path && answers?(&1, name))) do
          nil -> if sigil == "$", do: :dollar_text, else: :slash_text
          entry -> {:skill_input, entry}
        end

      sigil == "$" ->
        :dollar_text

      true ->
        :slash_text
    end
  end

  @doc """
  The question of a `/btw` prompt (ontic.runtime.session.req.side_chat),
  trimmed and possibly empty, or nil for any other text.
  """
  @spec side_chat(String.t() | nil) :: String.t() | nil
  def side_chat(text) do
    case route(text, nil) do
      {:side_chat, question} -> question
      _other -> nil
    end
  end

  @doc "Ontic's own commands as catalog entries, for a menu beside the harness's: `/btw` first."
  @spec ontic_entries() :: [entry()]
  def ontic_entries do
    btw = %{
      name: @btw,
      description: "Ask a side question in a drawer, without adding to this thread",
      hint: "question",
      aliases: [],
      kind: :command,
      path: nil,
      pinned?: false
    }

    own =
      for command <- ontic_commands(), command.name != @btw do
        %{
          name: command.name,
          description: clip(command[:description] || "", @description_max),
          hint: command[:hint],
          aliases: [],
          kind: :command,
          path: nil,
          pinned?: false
        }
      end

    [btw | own]
  end

  defp ontic(name), do: Enum.find(ontic_commands(), &(&1.name == name))

  defp ontic_commands do
    Ontic.Env.get(__MODULE__, []) |> Keyword.get(:ontic, [])
  end

  defp expand(%{prompt: prompt}, ""), do: prompt
  defp expand(%{prompt: prompt}, rest), do: prompt <> "\n\n" <> rest

  # A skill named mid-sentence: a sigil at the start or after a space, a
  # name that starts with a letter or underscore (so no price), then a space,
  # closing punctuation or the end (so no path).
  @mention ~r/(?<=\A|\s)([\/$])([\p{L}_](?:[\w:-]*\w)?)(?=\s|[.,;:!?)]|\z)/u
  # Fenced blocks (to their close or the end) and inline code spans.
  @fence ~r/^ {0,3}(`{3,}|~{3,})[^\n]*(?:\n.*?(?:\n {0,3}\1[^\n]*(?=\n|\z)|\z)|\z)/msu
  @inline ~r/(`+)(?!`).*?(?<!`)\1(?!`)/su

  @doc """
  The catalog skills `text` names anywhere, as `/name` or `$name` at its
  start or after a space: each `:skill` entry with a path, once, in the
  order first named. Names inside fenced or inline code never count, and
  neither do built-ins or commands, which act only at the start
  (`route/3`).
  """
  @spec mentions(String.t() | nil, [entry()]) :: [entry()]
  def mentions(text, entries) when is_binary(text) do
    skills = Enum.filter(entries, &(&1.kind == :skill and is_binary(&1.path)))

    if skills == [] do
      []
    else
      text
      |> mention_spans(skills)
      |> Enum.map(fn {_at, _len, entry} -> entry end)
      |> Enum.uniq_by(& &1.path)
    end
  end

  def mentions(_text, _entries), do: []

  @doc """
  `text` with each catalog skill named as `/name` outside code rewritten to
  `$name`, the mention Codex reads, so the text agrees with the skill input
  items beside it.
  """
  @spec dollar_mentions(String.t(), [entry()]) :: String.t()
  def dollar_mentions(text, entries) when is_binary(text) do
    skills = Enum.filter(entries, &(&1.kind == :skill and is_binary(&1.path)))

    text
    |> mention_spans(skills)
    |> Enum.reverse()
    |> Enum.reduce(text, fn {at, len, entry}, text ->
      <<head::binary-size(at), _token::binary-size(len), tail::binary>> = text
      head <> "$" <> entry.name <> tail
    end)
  end

  # Each catalog mention as {byte offset, byte length, entry}, read over
  # the text with its code masked so offsets still line up.
  defp mention_spans(text, skills) do
    masked = text |> mask(@fence) |> mask(@inline)

    for [{at, len}, _sigil, {name_at, name_len}] <-
          Regex.scan(@mention, masked, return: :index),
        name = binary_part(masked, name_at, name_len),
        entry = Enum.find(skills, &answers?(&1, name)),
        do: {at, len, entry}
  end

  defp mask(text, regex),
    do: Regex.replace(regex, text, fn code -> :binary.copy("x", byte_size(code)) end)

  @doc "The text Codex gets for a skill input: the `$name` mention, then the rest."
  @spec dollar_text(entry(), String.t()) :: String.t()
  def dollar_text(%{name: name}, text) do
    case parse(text) do
      # The space between stays as it is: a sender's line is a paragraph of its own.
      {sigil, typed, _rest} ->
        text = text |> String.trim() |> String.replace_prefix(sigil <> typed, "")
        "$" <> name <> text

      nil ->
        text
    end
  end
end
