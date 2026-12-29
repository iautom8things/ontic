defmodule OnticWeb.DiffComponents do
  @moduledoc """
  The pieces of the thread's diff drawer (`OnticWeb.DiffDrawer`,
  ontic.git_diff.drawer): a changed file's row and an open file's lines.
  Added and removed lines sit on the diff-add and diff-del washes with a
  + or - in their ink, so a change never rests on color alone and never
  reads as Working or Stuck.
  """
  use OnticWeb, :html

  @doc "The word for a file's status in the list."
  @spec status_word(atom()) :: String.t()
  def status_word(:modified), do: "Edited"
  def status_word(:added), do: "Added"
  def status_word(:deleted), do: "Deleted"
  def status_word(:renamed), do: "Renamed"
  def status_word(:copied), do: "Copied"
  def status_word(:untracked), do: "New"
  def status_word(:conflict), do: "Conflict"

  @doc "What a held file shows instead of its diff."
  @spec hold_words(atom()) :: String.t()
  def hold_words(:secret), do: "Hidden (may hold secrets)"
  def hold_words(:binary), do: "Binary file"
  def hold_words(:link), do: "Link, not opened"
  def hold_words(:outside), do: "Points outside the worktree"
  def hold_words(:special), do: "Not a regular file"
  def hold_words(:large), do: "Too large to show here"

  @doc """
  A changed file's row: its name over its folder (old then new for a rename or
  copy), its status word unless it is a plain edit, and its added and removed
  counts, or why it is held. A file that can open is a button that says whether
  it is open.
  """
  attr :file, :map, required: true
  attr :index, :any, required: true
  attr :open, :boolean, default: false
  attr :target, :any, required: true
  attr :event, :string, default: "file"
  attr :rest, :global, doc: "more phx-value-* for the event"

  def file_row(assigns) do
    ~H"""
    <button
      :if={is_nil(@file.hold)}
      type="button"
      id={"diff-file-#{@index}"}
      phx-click={@event}
      phx-value-path={@file.path}
      phx-target={@target}
      {@rest}
      aria-expanded={to_string(@open)}
      aria-controls={"diff-lines-#{@index}"}
      class="flex w-full min-w-0 flex-1 cursor-pointer items-start gap-2 px-4 py-2 text-left hover:bg-hover"
    >
      <.icon
        name={if(@open, do: "hero-chevron-down-mini", else: "hero-chevron-right-mini")}
        class="mt-[3px] size-4 shrink-0 text-icon"
      />
      <.file_parts file={@file} />
    </button>
    <div
      :if={@file.hold}
      id={"diff-file-#{@index}"}
      data-hold={@file.hold}
      class="flex w-full min-w-0 flex-1 items-start gap-2 px-4 py-2"
    >
      <.icon
        name={if(@file.hold == :secret, do: "hero-eye-slash-mini", else: "hero-document-mini")}
        class="mt-[3px] size-4 shrink-0 text-icon"
      />
      <.file_parts file={@file} />
    </div>
    """
  end

  attr :file, :map, required: true

  @doc """
  A changed file's name, its folder, its state and its counts, on a place where
  it opens nothing. The name comes first and the folder stands under it, each
  with break points of its own, so neither splits inside a word that fits. A
  screen reader hears the whole path, and hover shows it.
  """
  def file_parts(assigns) do
    %{path: path, old: old} = assigns.file
    {dir, name} = split_path(path)
    {old_dir, old_name} = split_path(old || path)

    assigns =
      assign(assigns,
        full: if(old in [nil, path], do: path, else: "#{old} → #{path}"),
        name: name,
        old_name: if(old_name != name, do: old_name),
        dir: if(old_dir != dir, do: here(dir), else: dir),
        old_dir: if(old_dir != dir, do: here(old_dir)),
        plain_edit: plain_edit?(assigns.file)
      )

    ~H"""
    <span title={@full} class="relative grid min-w-0 flex-1 gap-0.5">
      <span class="sr-only">{@full}</span>
      <span
        aria-hidden="true"
        data-file-name
        class="min-w-0 font-mono text-body-sm font-medium wrap-anywhere text-ink"
      >
        <span :if={@old_name} class="font-normal text-graphite">
          <.breaks parts={name_parts(@old_name)} /> →
        </span>
        <.breaks parts={name_parts(@name)} />
      </span>
      <span class="flex min-w-0 flex-wrap items-baseline gap-x-2 text-caption text-graphite">
        <span
          :if={@dir != ""}
          aria-hidden="true"
          data-file-dir
          class="min-w-0 font-mono wrap-anywhere"
        >
          <span :if={@old_dir}><.breaks parts={dir_parts(@old_dir)} /> →</span>
          <.breaks parts={dir_parts(@dir)} />
        </span>
        <span class="flex min-w-0 flex-wrap items-baseline gap-x-2">
          <span data-status={@file.status} class={@plain_edit && "sr-only"}>
            {status_word(@file.status)}
          </span>
          <span :if={@file.hold} data-hold-words>{hold_words(@file.hold)}</span>
          <span
            :if={is_nil(@file.hold) && (@file.added || @file.deleted)}
            data-file-counts
            class="flex shrink-0 gap-x-2 font-mono whitespace-nowrap"
          >
            <span :if={@file.added} class="text-diff-add-ink">+{@file.added}</span>
            <span :if={@file.deleted} class="text-diff-del-ink">-{@file.deleted}</span>
          </span>
        </span>
      </span>
    </span>
    """
  end

  attr :parts, :list, required: true

  defp breaks(assigns) do
    ~H"""
    <span phx-no-format><%= for part <- @parts do %>{part}<wbr /><% end %></span>
    """
  end

  # {"lib/app/", "file.ex"}, or {"", "mix.exs"} at the root. A nested repo git
  # lists as a folder ("vendor/lib/") keeps its slash on its name.
  defp split_path(path) do
    case Regex.run(~r{\A(.*/)?([^/]+/?)\z}s, path) do
      [_, dir, name] -> {dir, name}
      nil -> {"", path}
    end
  end

  # The root of the worktree, where a move names both folders.
  defp here(""), do: "./"
  defp here(dir), do: dir

  # A name breaks after _, after a dot and between the words of CamelCase. It
  # never breaks right before its extension (__init__.py), nor after the _ or the
  # dot it starts with (.formatter.exs).
  defp name_parts(name) do
    String.split(
      name,
      ~r{(?<=[^_.]_|[^_.]__)(?=[^_.])|(?<=[^.]\.)(?=[^.].*\.)|(?<=[a-z0-9])(?=[A-Z])},
      trim: true
    )
  end

  defp dir_parts(dir), do: String.split(dir, ~r{(?<=/)}, trim: true)

  # The counts, or why it is held, already say that the file was edited.
  defp plain_edit?(%{status: :modified} = file),
    do: (file.hold || file.added || file.deleted) != nil

  defp plain_edit?(_file), do: false

  @doc "Dense text for phone reading, or buttons for picking a screened excerpt."
  attr :reading, :boolean, default: false
  attr :id, :string, required: true
  attr :path, :string, default: nil
  attr :lines, :list, required: true
  attr :view, :atom, default: :unified
  attr :hide_whitespace, :boolean, default: false
  attr :pick, :any, default: nil, doc: "{from, to} line indexes, or nil"
  attr :target, :any, required: true

  def lines(assigns) do
    indexed =
      assigns.lines
      |> Enum.with_index()
      |> maybe_hide_whitespace(assigns.hide_whitespace)

    assigns =
      assigns
      |> assign(:indexed, indexed)
      |> assign(:split_rows, if(assigns.view == :split, do: pair_split_rows(indexed), else: []))

    ~H"""
    <div
      :if={@view == :split}
      id={@id}
      data-view="split"
      class="grid min-w-0 grid-cols-1 border-y border-line bg-canvas font-mono text-meta"
    >
      <%= for {row, row_i} <- Enum.with_index(@split_rows) do %>
        <%= case row do %>
          <% {:full, line, i} -> %>
            <.split_full
              id={"#{@id}-#{i}"}
              line={line}
              i={i}
              path={@path}
              reading={@reading}
              picked={picked?(@pick, i)}
              target={@target}
            />
          <% {:pair, left, right} -> %>
            <div
              id={"#{@id}-pair-#{row_i}"}
              class="grid min-w-0 grid-cols-2 divide-x divide-line"
            >
              <.split_cell
                id_prefix={@id}
                cell={left}
                side={:old}
                path={@path}
                reading={@reading}
                pick={@pick}
                target={@target}
              />
              <.split_cell
                id_prefix={@id}
                cell={right}
                side={:new}
                path={@path}
                reading={@reading}
                pick={@pick}
                target={@target}
              />
            </div>
        <% end %>
      <% end %>
    </div>
    <div
      :if={@view != :split}
      id={@id}
      data-view="unified"
      data-diff-path={@path}
      class={[
        "grid min-w-0 grid-cols-1 border-y border-line bg-canvas font-mono text-meta",
        "*:data-[kind=add]:bg-diff-add *:data-[kind=del]:bg-diff-del *:data-[kind=hunk]:bg-well *:data-[kind=hunk]:text-graphite *:data-[kind=note]:text-graphite",
        !@reading && "max-desk:*:min-h-(--o-hit) max-desk:*:items-center"
      ]}
    >
      <%= if @reading do %>
        <div
          :for={{line, i} <- @indexed}
          :key={i}
          id={"#{@id}-#{i}"}
          data-kind={line.kind}
          class="group/line relative flex w-full min-w-0 items-start text-left text-ink select-text"
        >
          <.content line={line} />
        </div>
      <% else %>
        <button
          :for={{line, i} <- @indexed}
          :key={i}
          type="button"
          id={"#{@id}-#{i}"}
          phx-click="line"
          phx-value-i={i}
          phx-value-path={@path}
          phx-target={@target}
          aria-current={picked?(@pick, i) && "true"}
          data-kind={line.kind}
          class="group/line relative flex w-full min-w-0 cursor-pointer items-start text-left text-ink hover:bg-hover current:before:absolute current:before:inset-y-1 current:before:left-0 current:before:w-0.5 current:before:rounded-full current:before:bg-ink"
        >
          <.content line={line} />
        </button>
      <% end %>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :line, :map, required: true
  attr :i, :integer, required: true
  attr :path, :string, default: nil
  attr :reading, :boolean, required: true
  attr :picked, :boolean, required: true
  attr :target, :any, required: true

  defp split_full(assigns) do
    ~H"""
    <%= if @reading do %>
      <div
        id={@id}
        data-kind={@line.kind}
        class="flex w-full min-w-0 items-start px-2 text-left select-text data-[kind=hunk]:bg-well data-[kind=hunk]:text-graphite data-[kind=note]:text-graphite"
      >
        <span class="min-w-0 flex-1 whitespace-pre-wrap wrap-anywhere" phx-no-format>{@line.text}</span>
      </div>
    <% else %>
      <button
        type="button"
        id={@id}
        phx-click="line"
        phx-value-i={@i}
        phx-value-path={@path}
        phx-target={@target}
        aria-current={@picked && "true"}
        data-kind={@line.kind}
        class="relative flex w-full min-w-0 cursor-pointer items-start px-2 text-left hover:bg-hover data-[kind=hunk]:bg-well data-[kind=hunk]:text-graphite data-[kind=note]:text-graphite current:before:absolute current:before:inset-y-1 current:before:left-0 current:before:w-0.5 current:before:rounded-full current:before:bg-ink"
      >
        <span class="min-w-0 flex-1 whitespace-pre-wrap wrap-anywhere" phx-no-format>{@line.text}</span>
      </button>
    <% end %>
    """
  end

  attr :id_prefix, :string, required: true
  attr :cell, :any, default: nil
  attr :side, :atom, required: true
  attr :path, :string, default: nil
  attr :reading, :boolean, required: true
  attr :pick, :any, default: nil
  attr :target, :any, required: true

  defp split_cell(%{cell: nil} = assigns) do
    ~H"""
    <div aria-hidden="true" class="min-w-0 bg-well"></div>
    """
  end

  defp split_cell(%{cell: {line, i}} = assigns) do
    assigns =
      assigns
      |> assign(:line, line)
      |> assign(:i, i)
      |> assign(:num, if(assigns.side == :old, do: line.old, else: line.new))
      |> assign(:picked, picked?(assigns.pick, i))

    ~H"""
    <%= if @reading do %>
      <div
        id={"#{@id_prefix}-#{@side}-#{@i}"}
        data-kind={@line.kind}
        class={[
          "group/line flex w-full min-w-0 items-start text-left text-ink select-text",
          @line.kind == :add && "bg-diff-add",
          @line.kind == :del && "bg-diff-del"
        ]}
      >
        <.split_cell_inner line={@line} num={@num} />
      </div>
    <% else %>
      <button
        type="button"
        id={"#{@id_prefix}-#{@side}-#{@i}"}
        phx-click="line"
        phx-value-i={@i}
        phx-value-path={@path}
        phx-target={@target}
        aria-current={@picked && "true"}
        data-kind={@line.kind}
        class={[
          "group/line relative flex w-full min-w-0 cursor-pointer items-start text-left text-ink hover:bg-hover current:before:absolute current:before:inset-y-1 current:before:left-0 current:before:w-0.5 current:before:rounded-full current:before:bg-ink",
          @line.kind == :add && "bg-diff-add",
          @line.kind == :del && "bg-diff-del"
        ]}
      >
        <.split_cell_inner line={@line} num={@num} />
      </button>
    <% end %>
    """
  end

  defp split_cell_inner(assigns) do
    ~H"""
    <span aria-hidden="true" class="w-10 shrink-0 pr-1 text-right text-graphite select-none">
      {@num}
    </span>
    <span
      aria-hidden="true"
      class={[
        "w-4 shrink-0 text-center select-none",
        @line.kind == :add && "text-diff-add-ink",
        @line.kind == :del && "text-diff-del-ink"
      ]}
    >
      {sign(@line.kind)}
    </span>
    <span class="min-w-0 flex-1 pr-2 whitespace-pre-wrap wrap-anywhere" phx-no-format>{@line.text}</span>
    """
  end

  defp content(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      data-gutter="old"
      class="w-10 shrink-0 pr-1 text-right text-graphite select-none max-desk:group-not-data-[kind=del]/line:hidden"
    >
      {@line.old}
    </span>
    <span
      aria-hidden="true"
      data-gutter="new"
      class="w-10 shrink-0 pr-1 text-right text-graphite select-none max-desk:group-data-[kind=del]/line:hidden"
    >
      {@line.new}
    </span>
    <span
      aria-hidden="true"
      class="w-4 shrink-0 text-center select-none group-data-[kind=add]/line:text-diff-add-ink group-data-[kind=del]/line:text-diff-del-ink"
    >
      {sign(@line.kind)}
    </span>
    <span class="min-w-0 flex-1 pr-3 whitespace-pre-wrap wrap-anywhere" phx-no-format>{@line.text}</span>
    """
  end

  @doc """
  Filters whitespace-only paired deletions/additions into context lines while
  preserving every line's original index so line-picking spans stay exact.
  """
  @spec filter_whitespace([{map(), non_neg_integer()}]) :: [{map(), non_neg_integer()}]
  def filter_whitespace(indexed), do: do_filter_ws(indexed, [])

  defp maybe_hide_whitespace(indexed, false), do: indexed
  defp maybe_hide_whitespace(indexed, true), do: filter_whitespace(indexed)

  defp do_filter_ws([], acc), do: Enum.reverse(acc)

  defp do_filter_ws([{%{kind: :del}, _} | _] = rest, acc) do
    {dels, after_dels} = Enum.split_while(rest, fn {l, _} -> l.kind == :del end)
    {adds, tail} = Enum.split_while(after_dels, fn {l, _} -> l.kind == :add end)

    if length(dels) == length(adds) and
         Enum.zip_with(dels, adds, fn {d, _}, {a, _} ->
           collapse_ws(d.text) == collapse_ws(a.text)
         end)
         |> Enum.all?() do
      ctx =
        Enum.zip_with(dels, adds, fn {d, _di}, {a, ai} ->
          {%{a | kind: :ctx, old: d.old}, ai}
        end)

      do_filter_ws(tail, Enum.reverse(ctx, acc))
    else
      keep =
        Enum.reject(dels ++ adds, fn {l, _} ->
          String.trim(l.text) == ""
        end)

      do_filter_ws(tail, Enum.reverse(keep, acc))
    end
  end

  defp do_filter_ws([{%{kind: :add} = line, i} | rest], acc) do
    if String.trim(line.text) == "" do
      do_filter_ws(rest, acc)
    else
      do_filter_ws(rest, [{line, i} | acc])
    end
  end

  defp do_filter_ws([item | rest], acc), do: do_filter_ws(rest, [item | acc])

  defp collapse_ws(text) when is_binary(text),
    do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  defp collapse_ws(_), do: ""

  @doc false
  @spec pair_split_rows([{map(), non_neg_integer()}]) :: [tuple()]
  def pair_split_rows(indexed), do: do_pair_split(indexed, [])

  defp do_pair_split([], acc), do: Enum.reverse(acc)

  defp do_pair_split([{%{kind: kind} = line, i} | rest], acc) when kind in [:hunk, :note] do
    do_pair_split(rest, [{:full, line, i} | acc])
  end

  defp do_pair_split([{%{kind: :ctx} = line, i} | rest], acc) do
    do_pair_split(rest, [{:pair, {line, i}, {line, i}} | acc])
  end

  defp do_pair_split([{%{kind: kind}, _} | _] = rest, acc) when kind in [:del, :add] do
    {dels, after_dels} = Enum.split_while(rest, fn {l, _} -> l.kind == :del end)
    {adds, tail} = Enum.split_while(after_dels, fn {l, _} -> l.kind == :add end)
    count = max(length(dels), length(adds))

    pairs =
      for idx <- 0..(count - 1) do
        {:pair, Enum.at(dels, idx), Enum.at(adds, idx)}
      end

    do_pair_split(tail, Enum.reverse(pairs, acc))
  end

  defp picked?({from, to}, i), do: i >= from and i <= to
  defp picked?(_pick, _i), do: false

  defp sign(:add), do: "+"
  defp sign(:del), do: "-"
  defp sign(_kind), do: ""
end
