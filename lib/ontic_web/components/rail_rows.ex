defmodule OnticWeb.RailRows do
  @moduledoc """
  How `OnticWeb.Rail` and /threads draw what `OnticWeb.RailList` put in place: a section's
  entries, a thread's row with its branch (ontic.web.shell.req.rail_trees), a thread group
  (ontic.web.shell.req.thread_groups), and the rows of helpers and councils
  (ontic.web.shell.req.helper_rows).
  """
  use OnticWeb, :html

  require Logger

  import OnticWeb.ShellComponents,
    only: [
      badge: 1,
      harness_slot: 1,
      instance_name: 0,
      nav_row: 1,
      thread_row: 1
    ]

  alias Ontic.Agents.Presence
  alias Ontic.ThreadGroups
  alias OnticWeb.{Glyphs, QuickAct, RailEntry, RailSelect, RailTree, RailTriage, ShellComponents}

  attr :id, :string, required: true, doc: "the section's, which starts each entry's id"
  attr :entries, :list, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  @doc "A section's entries, each an `OnticWeb.RailEntry` that is sent again only when it changed."
  def entries(assigns) do
    # A row's time reads "14:02" today and "Mon 14:02" tomorrow, so each day draws them anew.
    day = Date.to_iso8601(Ontic.Stamp.today())

    assigns =
      assign(assigns,
        entries:
          for entry <- once(assigns.entries) do
            own(entry, assigns) |> Map.put(:id, "#{assigns.id}-#{day}-#{entry_key(entry)}")
          end
      )

    ~H"""
    <.live_component
      :for={entry <- @entries}
      module={RailEntry}
      id={entry.id}
      entry={entry.entry}
      link={@link}
      open={entry.open}
      target={@target}
      rename={entry.rename}
      here={@here}
      size={@size}
      unfolded={entry.unfolded}
      selecting={entry.selecting}
    />
    """
  end

  # Two components with one id would end the page, so a second entry with the same key is
  # left out. No list should hold one, so the log names each such key once.
  defp once(entries) do
    kept = Enum.uniq_by(entries, &entry_key/1)
    twice = if length(kept) < length(entries), do: entries -- kept, else: []

    for entry <- twice,
        key = entry_key(entry),
        seen = {__MODULE__, :twice, key},
        :persistent_term.get(seen, nil) == nil do
      :persistent_term.put(seen, true)
      Logger.warning("The sidebar left out a second entry with the key #{key}.")
    end

    kept
  end

  defp entry_key({:row, row}), do: row[:key] || row.slug
  defp entry_key({:group, group}), do: "group:#{group.id}"
  defp entry_key({:failures, failures}), do: "failures:" <> failures.why

  # Of what the whole list knows, only what this entry draws: the open thread, the unfolded
  # branches and the picked rows when they are in it, and the new name when it is this group's.
  defp own(entry, %{open: open, unfolded: unfolded, rename: rename, selecting: selecting}) do
    rows = entry_rows(entry)
    keys = MapSet.new([entry_key(entry) | Enum.flat_map(rows, &keys_down/1)])

    %{
      entry: entry,
      open: if(Enum.any?(rows, &RailTree.holds?(&1, open)), do: open),
      rename: if(rename && entry_key(entry) == "group:#{rename.id}", do: rename),
      unfolded: unfolded && MapSet.intersection(unfolded, keys),
      selecting: selecting && picked(rows, selecting)
    }
  end

  # The note stands in the bar, so no entry gets it.
  defp picked(rows, %{slugs: slugs}) do
    slugs = for %{slug: slug} <- RailTree.rows(rows), slug in slugs, into: MapSet.new(), do: slug
    %{slugs: slugs, note: nil}
  end

  defp entry_rows({:row, row}), do: [row]
  defp entry_rows({:group, group}), do: group.members
  defp entry_rows({:failures, failures}), do: failures.rows

  # Every key a fold under this row can have (`branch/1`).
  defp keys_down(row) do
    key = row[:key]
    [key, "more:#{key}", "finished:#{key}" | Enum.flat_map(row[:under] || [], &keys_down/1)]
  end

  attr :entry, :any, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40

  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  @doc "One of `OnticWeb.RailList.list/2`'s entries: a thread group, the ones one failure stopped, or a thread's rows."
  def entry(%{entry: {:failures, failures}} = assigns) do
    id = "failures-" <> String.replace(failures.why, ~r/[^a-z]+/, "-")
    key = "failures:" <> failures.why
    push = if assigns.target, do: [target: assigns.target], else: []

    assigns =
      assign(assigns,
        id: id,
        why: failures.why,
        rows: failures.rows,
        open?: unfolded?(assigns.unfolded, key),
        # Folded it still draws the row that is the open thread's or stands above it.
        drawn:
          if(unfolded?(assigns.unfolded, key),
            do: failures.rows,
            else: Enum.filter(failures.rows, &RailTree.holds?(&1, assigns.open))
          ),
        fold: JS.push("toggle_tree", [value: %{key: key}] ++ push),
        dismiss:
          JS.push(
            "dismiss_all",
            [value: %{rows: Enum.map(failures.rows, &RailTriage.ask/1)}] ++ push
          )
      )

    ~H"""
    <div id={@id} data-failures={length(@rows)}>
      <div class="flex min-h-(--o-row) items-center gap-1.5 pr-0.5 pl-1 max-desk:min-h-(--o-hit)">
        <.icon_button
          id={@id <> "-toggle"}
          icon={if(@open?, do: "hero-chevron-down-mini", else: "hero-chevron-right-mini")}
          label={if(@open?, do: "Fold the stuck ones", else: "Show the stuck ones")}
          size="xs"
          aria-expanded={to_string(@open?)}
          aria-controls={@id <> "-rows"}
          phx-click={@fold}
        />
        <span class="min-w-0 flex-1 line-clamp-2 text-meta leading-meta font-semibold text-stuck-ink">
          {length(@rows)} stuck, {@why}
        </span>
        <.button
          id={@id <> "-dismiss"}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click={@dismiss}
        >
          Dismiss all
        </.button>
      </div>
      <div :if={@drawn != []} id={@id <> "-rows"}>
        <.thread_block
          :for={row <- @drawn}
          row={row}
          link={@link}
          open={@open}
          target={@target}
          here={@here}
          size={@size}
          unfolded={@unfolded}
          selecting={@selecting}
        />
      </div>
    </div>
    """
  end

  def entry(%{entry: {:group, group}} = assigns) do
    assigns = assign(assigns, :group, group)

    ~H"""
    <.group_tree
      group={@group}
      link={@link}
      open={@open}
      target={@target}
      rename={@rename}
      here={@here}
      size={@size}
      unfolded={@unfolded}
      selecting={@selecting}
    />
    """
  end

  def entry(%{entry: {:row, row}} = assigns) do
    assigns = assign(assigns, :row, row)

    ~H"""
    <.thread_block
      row={@row}
      link={@link}
      open={@open}
      target={@target}
      here={@here}
      size={@size}
      unfolded={@unfolded}
      selecting={@selecting}
    />
    """
  end

  @doc """
  One thread's rows, the rail's and /threads' alike: its `<.thread_row>` with
  its one-click actions (`OnticWeb.RailTriage`) and what stands under it
  (`branch/1`) once its key is in `unfolded`. `link`
  takes a path and gives the row's link; `open` is the open thread's slug, which
  lights its row. `here` names this machine on a row that runs or needs the
  owner; a row at rest stays one line and wears no name.
  """
  attr :row, :map, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40, doc: "the row's mark size, 32 in the desk rail"
  attr :unfolded, :any, default: nil, doc: "the keys of the rows whose branch shows"
  attr :selecting, :any, default: nil

  def thread_block(%{row: %{project_row?: true}} = assigns) do
    assigns = assign(assigns, :dom, "tree-" <> String.replace(assigns.row.slug, ":", "-"))

    ~H"""
    <div class="o-triage-row">
      <.nav_row navigate={@row.path} id={@dom} size="compact" data-project-row>
        <span
          class={[
            "grid shrink-0 place-items-center",
            if(@size == 32, do: "w-(--o-av-32)", else: "w-(--o-av-40)")
          ]}
          aria-hidden="true"
        >
          <Glyphs.kind_glyph kind={:project} class="size-3.5" />
        </span>
        <span class="min-w-0 flex-1 truncate text-body-sm leading-meta" data-name>{@row.label}</span>
        <ShellComponents.active_slot row={@row} />
        <.harness_slot />
      </.nav_row>
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      unfolded={@unfolded}
      selecting={@selecting}
    />
    """
  end

  def thread_block(assigns) do
    row = assigns.row
    live? = row[:presence] in [:working, :waiting, :stuck] and row[:tuck] == nil
    dom = row[:id] || "thread-row-" <> row.slug

    swipe =
      if assigns.target == nil and assigns.selecting == nil,
        do: RailTriage.swipe_actions(row),
        else: %{right: [], left: []}

    assigns =
      assign(assigns,
        dom: dom,
        machine: row[:instance] || if(live?, do: assigns.here),
        swipe_right: if(swipe.right != [], do: Enum.join(swipe.right, " ")),
        swipe_left: if(swipe.left != [], do: Enum.join(swipe.left, " "))
      )

    ~H"""
    <div
      class="o-triage-row"
      data-swipe-row={(@swipe_right || @swipe_left) && @dom}
      data-swipe-right={@swipe_right}
      data-swipe-left={@swipe_left}
    >
      <.thread_row
        row={@row}
        link={row_link(@link, @row.path, @selecting)}
        active={@open == @row.slug}
        id={@dom}
        instance={@machine}
        offline={@row[:offline] || false}
        size={@size}
      />
      <RailSelect.box :if={@selecting} row={@row} dom={@dom} selecting={@selecting} target={@target} />
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} />
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions row={@row} dom={@dom} target={@target} />
      <RailTriage.quick :if={@target && @selecting == nil} row={@row} dom={@dom} />
      <.link
        :if={@row[:by] && @row.by.path && @selecting == nil}
        {@link.(@row.by.path) |> Keyword.delete(:"data-thread-row")}
        id={@dom <> "-by"}
        class="o-row-by"
        aria-label={"Open " <> @row.by.name <> ", which started " <> @row.label}
      >
      </.link>
      <.menu_dots :if={@target == nil and @selecting == nil} row={@row} dom={@dom} />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      unfolded={@unfolded}
      selecting={@selecting}
    />
    """
  end

  # In Select mode the row's checkbox takes its place in the Tab order.
  defp row_link(link, path, nil), do: link.(path)
  defp row_link(link, path, _selecting), do: link.(path) ++ [tabindex: "-1"]

  attr :row, :map, required: true
  attr :dom, :string, required: true

  # The tap that opens a row's menu on /threads, which has no rail to be the
  # target. A row with a one-click action has no room for a third finger target,
  # and Select mode has a checkbox in place of a menu.
  defp menu_dots(assigns) do
    ~H"""
    <div :if={RailTriage.for_row(@row) == []} class="o-row-actions">
      <.row_menu_button id={@dom <> "-menu"} row={@dom} />
    </div>
    """
  end

  @doc """
  A thread group (ontic.web.shell.req.thread_groups), #thread-group-<id>:
  a heading with a fold control, the group's name, how many threads it
  holds (`<.badge tone={:quiet}>`) and a menu with Rename and Ungroup, then
  its threads' rows (`thread_block/1`) on a curved line down their left.
  Folded, the heading also carries its most urgent row's mark with that
  row's presence ring and the summed waiting count, and only the open
  thread's row stays under it. `target` routes its events to the rail;
  /threads passes none. `rename` holds the group being renamed and its
  form, which opens as a popover under the heading.
  """
  attr :group, :map,
    required: true,
    doc: "id, name, collapsed and members, rows most urgent first"

  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :here, :string, default: nil
  attr :size, :integer, default: 40, doc: "its rows' mark size, 32 in the desk rail"
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  def group_tree(assigns) do
    %{group: group, open: open} = assigns
    urgent = Enum.min_by(group.members, &urgency(&1.presence))
    waiting = Enum.sum(Enum.map(group.members, &waiting/1))
    id = "thread-group-" <> group.id

    assigns =
      assign(assigns,
        id: id,
        urgent: urgent,
        waiting: waiting,
        ring: if(urgent.presence == :waiting and waiting > 0, do: nil, else: urgent.presence),
        rows:
          if(group.collapsed,
            do: Enum.filter(group.members, &holds?(&1, open)),
            else: group.members
          ),
        push: if(assigns.target, do: [target: assigns.target], else: []),
        renaming: assigns.rename && assigns.rename.id == group.id && assigns.rename.form
      )

    {rows, folded} = fold_workers(assigns.rows, open)
    working = Enum.count(folded, &(&1[:presence] == :working))
    assigns = assign(assigns, rows: rows, folded: folded, working: working)

    ~H"""
    <div id={@id} class="o-group mt-1.5" data-collapsed={to_string(@group.collapsed)}>
      <div class="relative flex min-h-(--o-row) items-center gap-1.5 rounded-lg pr-0.5 pl-1 max-desk:min-h-(--o-hit)">
        <.icon_button
          id={@id <> "-toggle"}
          icon={if(@group.collapsed, do: "hero-chevron-right-mini", else: "hero-chevron-down-mini")}
          label={if(@group.collapsed, do: "Show " <> @group.name, else: "Fold " <> @group.name)}
          size="xs"
          aria-expanded={to_string(!@group.collapsed)}
          aria-controls={@id <> "-rows"}
          phx-click={JS.push("toggle_group", [value: %{id: @group.id}] ++ @push)}
        />
        <span class="min-w-0 flex-1 truncate text-meta leading-meta font-semibold text-ink" data-name>
          {@group.name}
        </span>
        <span :if={@group.collapsed} class="flex shrink-0 items-center gap-1.5" data-rollup>
          <.agent_mark mark={@urgent.mark} size={24} presence={@ring} />
          <QuickAct.count_button
            :if={@waiting > 0}
            id={@id <> "-waiting"}
            rows={waiting_rows(@group.members)}
            count={@waiting}
            name={@group.name}
          />
          <span class="sr-only">{Ontic.Agents.Presence.word(@urgent.presence)}</span>
        </span>
        <.badge tone={:quiet} id={@id <> "-count"}>{length(@group.members)}</.badge>
        <.menu id={@id <> "-menu"} label={@group.name}>
          <:trigger
            icon="hero-ellipsis-horizontal-mini"
            label={"Open menu for " <> @group.name}
            class="desk:size-6 desk:rounded-sm desk:*:size-3.5"
          />
          <:item
            id={@id <> "-rename"}
            icon="hero-pencil-square-mini"
            on_pick={JS.push("rename_group", [value: %{id: @group.id}] ++ @push)}
          >
            Rename
          </:item>
          <:item
            id={@id <> "-ungroup"}
            icon="hero-squares-2x2-mini"
            on_pick={JS.push("ungroup", [value: %{id: @group.id}] ++ @push)}
          >
            Ungroup
          </:item>
        </.menu>
        <.sheet
          :if={@renaming}
          id={@id <> "-rename-sheet"}
          close={JS.push("cancel_rename", @push)}
          anchor={"#" <> @id <> "-toggle"}
          align={:start}
          class="desk:max-w-full"
          focus={"#" <> @id <> "-name"}
          role="dialog"
          aria-label={"Rename " <> @group.name}
        >
          <.form
            for={@renaming}
            id={@id <> "-rename-form"}
            phx-submit={JS.push("save_group_name", [value: %{id: @group.id}] ++ @push)}
            class="grid gap-3"
          >
            <.input
              field={@renaming[:name]}
              id={@id <> "-name"}
              type="text"
              label="Group name"
              maxlength={ThreadGroups.Group.name_max()}
              autocomplete="off"
            />
            <div class="flex justify-end gap-2">
              <.button
                type="button"
                size="sm"
                intent={:tertiary}
                phx-click={JS.push("cancel_rename", @push)}
              >
                Cancel
              </.button>
              <.button type="submit" size="sm" intent={:primary}>Rename group</.button>
            </div>
          </.form>
        </.sheet>
      </div>
      <div id={@id <> "-rows"} class="o-group-rows">
        <%!-- A one-line quiet row is 32 px tall, so its elbow meets it
             20 px down rather than at a two-line row's middle. --%>
        <div
          :for={row <- @rows}
          class={[
            "o-group-member",
            (is_nil(row[:instance]) and is_nil(row[:finished_at]) and
               ShellComponents.compact_row?(row, @size)) &&
              "before:h-5!"
          ]}
        >
          <.thread_block
            row={row}
            link={@link}
            open={@open}
            target={@target}
            here={@here}
            size={@size}
            unfolded={@unfolded}
            selecting={@selecting}
          />
        </div>
        <div :if={@folded != []} class="o-group-member before:h-5!">
          <.worker_fold
            id={@id <> "-workers"}
            count={length(@folded)}
            working={@working}
            size={@size}
          >
            <.thread_block
              :for={row <- @folded}
              row={row}
              link={@link}
              open={@open}
              target={@target}
              here={@here}
              size={@size}
              unfolded={@unfolded}
              selecting={@selecting}
            />
          </.worker_fold>
        </div>
      </div>
    </div>
    """
  end

  # A group's worker rows that work or sit idle fold into one line
  # (`worker_fold/1`) after its threads, once two or more of them would. A
  # waiting or stuck worker and the open one keep their rows, so grouping
  # never hides what needs you.
  defp fold_workers(rows, open) do
    {foldable, kept} = Enum.split_with(rows, &foldable?(&1, open))
    if length(foldable) > 1, do: {kept, foldable}, else: {rows, []}
  end

  defp foldable?(row, open) do
    row[:ref] != nil and row[:presence] not in [:waiting, :stuck] and (row[:count] || 0) == 0 and
      not holds?(row, open)
  end

  defp waiting_rows(rows) do
    for row <- rows, (row[:count] || 0) > 0, do: row
  end

  defp waiting(row), do: row[:count] || 0

  @doc """
  A live helper under its parent's row, #thread-row-<helper id>: the
  parent's mark with the helper's ring, its title, or what it runs when it has
  none, and its presence word for screen readers, since the ring and the group
  say it at a glance. Its harness mark says what it runs on hover. The rail and
  /threads draw it.
  """
  attr :row, :map, required: true
  attr :link, :list, required: true
  attr :active, :boolean, default: false
  attr :level, :integer, default: 1

  def helper_row(assigns) do
    count = assigns.row[:count] || 0
    ring = if count > 0 and assigns.row.presence == :waiting, do: nil, else: assigns.row.presence
    assigns = assign(assigns, count: count, ring: ring)

    ~H"""
    <.nav_row
      {@link}
      id={"thread-row-" <> @row.slug}
      current={@active}
      data-thread-row
      data-helper-row
      data-presence={@row.presence}
      class={[indent(@level), "max-desk:min-h-(--o-hit)"]}
    >
      <.agent_mark mark={@row.mark} size={24} presence={@ring} />
      <span class="min-w-0 flex-1 truncate" data-name>{@row[:title] || @row.label}</span>
      <span class="sr-only" data-word>{Ontic.Agents.Presence.word(@row.presence)}</span>
      <.badge :if={@count > 0} id={"thread-row-" <> @row.slug <> "-count"}>{@count}</.badge>
      <.harness_slot harness={@row[:harness]} runs={ShellComponents.harness_tip(@row)} />
    </.nav_row>
    """
  end

  # Whether a row is the open thread's, or holds it at any depth.
  defp holds?(row, open), do: RailTree.holds?(row, open)

  @doc """
  The buttons of a row that others stand under (ontic.web.shell.req.rail_tree),
  beside its link: a chevron before its mark and the green count of what works or
  waits below it, at any depth. Both unfold its branch. The count says on hover and
  to screen readers how many are threads, workers and helpers. With nothing to
  unfold the count is no button.
  """
  attr :row, :map, required: true
  attr :dom, :string, required: true, doc: "the id of the row's link"
  attr :unfolded, :any, default: nil, doc: "the keys of the unfolded rows"
  attr :target, :any, default: nil
  attr :level, :integer, default: 0

  def tree_buttons(assigns) do
    %{row: row} = assigns
    open? = unfolded?(assigns.unfolded, row[:key])
    count = RailTree.active_count(row)

    assigns =
      assign(assigns,
        open?: open?,
        count: count,
        branch?: branch?(row),
        words: active_words(row),
        push:
          JS.push(
            "toggle_tree",
            [value: %{key: row[:key]}] ++
              if(assigns.target, do: [target: assigns.target], else: [])
          )
      )

    ~H"""
    <div
      :if={@branch?}
      class="o-row-fold"
      data-level={@level}
      data-below={Jason.encode!(folded_slugs(@row, @unfolded))}
    >
      <.icon_button
        id={"tree-fold-" <> @dom}
        icon={if(@open?, do: "hero-chevron-down-micro", else: "hero-chevron-right-micro")}
        label={if(@open?, do: "Fold ", else: "Unfold ") <> @row.label}
        size="xs"
        aria-expanded={to_string(@open?)}
        aria-controls={"tree-rows-" <> @dom}
        phx-click={@push}
      />
    </div>
    <div
      :if={@count > 0}
      class="o-row-active"
      data-active={@count}
      data-digits={@count |> Integer.digits() |> length()}
    >
      <.button
        :if={@branch?}
        id={"tree-count-" <> @dom}
        type="button"
        intent={:tertiary}
        size="xs"
        title={@words}
        aria-label={
          if(@open?,
            do: "Hide #{@count} running under #{@row.label}",
            else: "Show #{@count} running under #{@row.label}"
          ) <> ": " <> @words
        }
        aria-expanded={to_string(@open?)}
        aria-controls={"tree-rows-" <> @dom}
        phx-click={@push}
        class="rounded-full p-0! desk:h-5! desk:min-h-0! max-desk:min-w-(--o-hit)"
      >
        <.active_pill count={@count} />
      </.button>
      <span :if={!@branch?} title={@words} role="img" aria-label={@words}>
        <.active_pill count={@count} />
      </span>
    </div>
    """
  end

  # The threads a row's closed folds keep out of sight, whose drafts it speaks for. A row
  # that shows speaks for its own.
  defp folded_slugs(row, unfolded) do
    branch = row[:branch] || %{shown: [], more: [], finished: []}

    if unfolded?(unfolded, row[:key]) do
      for part <- [:more, :finished],
          not unfolded?(unfolded, "#{part}:#{row.key}"),
          below <- branch[part],
          slug <- slugs_down(below),
          do: slug
    else
      helper_slugs(row) ++ Enum.flat_map(row[:under] || [], &slugs_down/1)
    end
  end

  defp slugs_down(row),
    do: [row.slug | helper_slugs(row)] ++ Enum.flat_map(row[:under] || [], &slugs_down/1)

  defp helper_slugs(row), do: Enum.map(row[:helpers] || [], & &1.slug)

  attr :count, :integer, required: true

  defp active_pill(assigns) do
    ~H"""
    <span class="flex h-5 min-w-(--row-live) items-center justify-center gap-0.5 rounded-full bg-live-wash px-0.5 text-caption leading-flat font-medium text-live-ink tabular-nums">
      <i aria-hidden="true" class="size-1.25 shrink-0 rounded-round bg-live"></i>
      {if(@count > 99, do: "99+", else: @count)}
    </span>
    """
  end

  defp active_words(row) do
    active = Map.merge(%{threads: 0, workers: 0, helpers: 0}, row[:active] || %{})

    for {n, one, many} <- [
          {active.threads, "thread", "threads"},
          {active.workers, "worker", "workers"},
          {active.helpers, "helper", "helpers"}
        ],
        n > 0 do
      "#{n} #{if n == 1, do: one, else: many}"
    end
    |> Enum.join(", ")
  end

  defp unfolded?(nil, _key), do: false
  defp unfolded?(unfolded, key), do: key in unfolded

  defp branch?(row) do
    (row[:helpers] || []) != [] or
      Enum.any?(row[:branch] || %{}, fn {_part, rows} -> rows != [] end)
  end

  @doc """
  What stands under a row (ontic.web.shell.req.rail_tree). Unfolded: its live
  helpers, its rows with their own branches, then the idle ones past the fifth and,
  under All, the ended ones, each behind a line that says how many. Folded it
  draws nothing but the open thread's row, so that one always lights. The rows
  indent by one step and then a second, however deep the tree goes.
  """
  attr :row, :map, required: true
  attr :dom, :string, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil
  attr :level, :integer, default: 1

  def branch(assigns) do
    %{row: row, open: open, unfolded: unfolded} = assigns
    open? = unfolded?(unfolded, row[:key])
    branch = row[:branch] || %{shown: [], more: [], finished: []}
    helpers = row[:helpers] || []
    lit = if not open? and open != nil and row[:slug] != open, do: RailTree.find(row, open)

    assigns =
      assign(assigns,
        helpers:
          cond do
            open? -> helpers
            lit == nil -> Enum.filter(helpers, &(&1.slug == open))
            true -> []
          end,
        rows: if(open?, do: branch.shown, else: []),
        lit: lit,
        folds:
          for(
            {part, noun} <- [more: "more", finished: "finished"],
            open?,
            rows = branch[part],
            rows != [],
            do: %{key: "#{part}:#{row.key}", part: part, noun: noun, rows: rows}
          )
      )

    ~H"""
    <div
      :if={@helpers != [] or @rows != [] or @lit != nil or @folds != []}
      id={"tree-rows-" <> @dom}
      data-tree-rows
    >
      <.helper_rows helpers={@helpers} link={@link} open={@open} level={@level} />
      <.nested_row
        :if={@lit}
        row={@lit}
        link={@link}
        open={@open}
        target={@target}
        unfolded={@unfolded}
        selecting={@selecting}
        level={@level}
      />
      <%= for row <- @rows do %>
        <.nested_row
          row={row}
          link={@link}
          open={@open}
          target={@target}
          unfolded={@unfolded}
          selecting={@selecting}
          level={@level}
        />
      <% end %>
      <%= for fold <- @folds do %>
        <.button
          id={"tree-#{fold.part}-#{@dom}"}
          type="button"
          intent={:tertiary}
          size="xs"
          class={["group/away justify-start gap-1.5", indent(@level)]}
          aria-expanded={to_string(unfolded?(@unfolded, fold.key))}
          phx-click={
            JS.push(
              "toggle_tree",
              [value: %{key: fold.key}] ++ if(@target, do: [target: @target], else: [])
            )
          }
        >
          <.icon
            name="hero-chevron-right-micro"
            class="size-3.5 text-icon group-aria-expanded/away:rotate-90"
          />
          <span class="text-graphite">{length(fold.rows)} {fold.noun}</span>
        </.button>
        <%= if unfolded?(@unfolded, fold.key) do %>
          <%= for row <- fold.rows do %>
            <.nested_row
              row={row}
              link={@link}
              open={@open}
              target={@target}
              unfolded={@unfolded}
              selecting={@selecting}
              level={@level}
            />
          <% end %>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp indent(1), do: "pl-8!"
  defp indent(_deeper), do: "pl-14!"

  attr :row, :map, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil
  attr :level, :integer, default: 1

  # Where a pinned row would stand: a thin line that leads up to it.
  defp nested_row(%{row: %{pin_of: _key}} = assigns) do
    ~H"""
    <button
      type="button"
      id={"pin-of-" <> @row.dom}
      data-pin-of={@row.dom}
      phx-click={
        JS.push(
          "go_to_pin",
          [value: %{dom: @row.dom}] ++ if(@target, do: [target: @target], else: [])
        )
      }
      aria-label={"#{ShellComponents.row_name(@row)}, pinned above. Go to it."}
      class={[
        "flex h-7 w-full cursor-pointer items-center gap-3 rounded-lg pr-2.5 text-left text-caption leading-caption text-graphite hover:bg-hover max-desk:h-(--o-hit)",
        indent(@level)
      ]}
    >
      <span class="grid w-6 shrink-0 place-items-center" aria-hidden="true">
        <.icon name={Ontic.Icons.of(:pin)} class="size-3 text-icon" />
      </span>
      <span class="min-w-0 truncate">{ShellComponents.row_name(@row)}</span>
    </button>
    """
  end

  defp nested_row(assigns) do
    %{row: row} = assigns
    # Under a row of another machine, one of this machine says so too.
    under_there? = match?(%{above: %{instance: name}} when is_binary(name), row)
    dom = row[:id] || "thread-row-" <> row.slug

    swipe =
      if assigns.target == nil and assigns.selecting == nil,
        do: RailTriage.swipe_actions(row),
        else: %{right: [], left: []}

    assigns =
      assign(assigns,
        dom: dom,
        machine: row[:instance] || if(under_there?, do: instance_name()),
        row: Map.put_new_lazy(row, :sub, fn -> Presence.word(row.presence) end),
        swipe_right: if(swipe.right != [], do: Enum.join(swipe.right, " ")),
        swipe_left: if(swipe.left != [], do: Enum.join(swipe.left, " "))
      )

    ~H"""
    <div
      class="o-triage-row"
      data-swipe-row={(@swipe_right || @swipe_left) && @dom}
      data-swipe-right={@swipe_right}
      data-swipe-left={@swipe_left}
    >
      <.nav_row
        {row_link(@link, @row.path, @selecting)}
        id={@dom}
        current={@open == @row.slug}
        data-thread-row
        data-row-grid
        data-sky={OnticWeb.Skyline.any?(@row)}
        data-presence={@row.presence}
        data-level={@level}
        title={ShellComponents.row_title(@row)}
        class={[indent(@level), "max-desk:min-h-(--o-hit)"]}
      >
        <span class="relative inline-grid shrink-0" data-mark-slot>
          <.agent_mark mark={@row.mark} size={24} presence={ring(@row)} />
          <ShellComponents.unread_dot
            :if={@row[:unread?] == true and @open != @row.slug}
            id={@dom <> "-unread"}
          />
        </span>
        <span class="flex min-w-0 flex-1 flex-col gap-0.5" data-row-main>
          <span class="flex min-w-0" data-name>
            <ShellComponents.name_of
              name={ShellComponents.row_name(@row)}
              guards={@row[:guard_count] || 0}
              guard={@row[:guard]}
            />
          </span>
          <ShellComponents.act_room row={@row} />
          <ShellComponents.machine_line :if={@machine} row={@row} instance={@machine} />
          <span :if={!@machine} class="o-row-line flex-col text-caption">
            <ShellComponents.row_meta
              row={@row}
              bare={@row.presence == :working}
              quiet?={@row.presence in [:idle, :off]}
              class="text-caption leading-caption"
            />
          </span>
        </span>
        <OnticWeb.Skyline.picture row={@row} />
        <.badge :if={(@row[:count] || 0) > 0} id={@dom <> "-count"}>
          {@row.count}
        </.badge>
        <ShellComponents.active_slot row={@row} />
        <.harness_slot harness={@row[:harness]} runs={ShellComponents.harness_tip(@row)} />
      </.nav_row>
      <RailSelect.box :if={@selecting} row={@row} dom={@dom} selecting={@selecting} target={@target} />
      <.tree_buttons row={@row} dom={@dom} unfolded={@unfolded} target={@target} level={@level} />
      <QuickAct.row_count row={@row} dom={@dom} />
      <RailTriage.actions
        row={@row}
        dom={@dom}
        target={@target}
      />
      <RailTriage.quick :if={@target && @selecting == nil} row={@row} dom={@dom} />
      <.menu_dots :if={@target == nil and @selecting == nil} row={@row} dom={@dom} />
    </div>
    <.branch
      row={@row}
      dom={@dom}
      link={@link}
      open={@open}
      target={@target}
      unfolded={@unfolded}
      selecting={@selecting}
      level={@level + 1}
    />
    """
  end

  # A row that shows the orange count drops the orange ring.
  defp ring(%{presence: :waiting, count: count}) when count > 0, do: nil
  defp ring(row), do: row.presence

  @doc """
  A thread's live helpers in the order they come: a lone helper as its
  `helper_row/1`, the members of one council as one `council_row/1`.
  `link` takes a path and gives the row's link; `open` is the slug of the
  open thread, which lights its row.
  """
  attr :helpers, :list, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :level, :integer, default: 1

  def helper_rows(assigns) do
    ~H"""
    <%= for group <- helper_groups(@helpers) do %>
      <%= case group do %>
        <% {:council, council} -> %>
          <.council_row
            council={council}
            link={@link.(hd(council.members).path)}
            active={@open in Enum.map(council.members, & &1.slug)}
            level={@level}
          />
        <% {:helper, helper} -> %>
          <.helper_row
            row={helper}
            link={@link.(helper.path)}
            active={@open == helper.slug}
            level={@level}
          />
      <% end %>
    <% end %>
    """
  end

  @doc """
  Helper rows grouped: `{:helper, row}` for a lone helper, `{:council,
  %{id:, topic:, mark:, presence:, members:}}` for the live members of one
  council, which come together in seat order (`Ontic.Agents.Presence.helpers/0`).
  """
  @spec helper_groups([map()]) :: [{:helper, map()} | {:council, map()}]
  def helper_groups(helpers) do
    helpers
    |> Enum.chunk_by(&(&1[:council] && &1.council.id))
    |> Enum.flat_map(fn
      [%{council: %{id: id, topic: topic}} | _] = members ->
        [
          {:council,
           %{
             id: id,
             topic: topic,
             mark: hd(members).mark,
             presence: council_presence(members),
             members: members
           }}
        ]

      lone ->
        Enum.map(lone, &{:helper, &1})
    end)
  end

  # The council reads as its most urgent member does.
  @urgency [:stuck, :waiting, :working, :idle, :off]
  defp council_presence(members), do: Enum.min_by(Enum.map(members, & &1.presence), &urgency/1)

  defp urgency(presence), do: Enum.find_index(@urgency, &(&1 == presence)) || length(@urgency)

  @doc """
  The live members of one council as one row under their parent's,
  #thread-row-council-<id>: the parent's mark with the council's most
  urgent presence, "Council on <topic>", each member's harness mark and how
  many sit on it. It opens the first member's thread.
  """
  attr :council, :map, required: true
  attr :link, :list, required: true
  attr :active, :boolean, default: false
  attr :level, :integer, default: 1

  def council_row(assigns) do
    waiting = Enum.reduce(assigns.council.members, 0, &(&2 + (&1[:count] || 0)))

    ring =
      if waiting > 0 and assigns.council.presence == :waiting,
        do: nil,
        else: assigns.council.presence

    assigns = assign(assigns, waiting: waiting, ring: ring)

    ~H"""
    <.nav_row
      {@link}
      id={"thread-row-council-" <> @council.id}
      current={@active}
      data-thread-row
      data-council-row
      data-presence={@council.presence}
      title={"Council on " <> @council.topic}
      class={[indent(@level), "max-desk:min-h-(--o-hit)"]}
    >
      <.agent_mark mark={@council.mark} size={24} presence={@ring} />
      <span class="min-w-0 flex-1 truncate" data-name>Council on {@council.topic}</span>
      <.badge :if={@waiting > 0} id={"thread-row-council-" <> @council.id <> "-count"}>
        {@waiting}
      </.badge>
      <span class="flex shrink-0 items-center gap-0.5" data-harnesses>
        <span
          :for={member <- @council.members}
          class="relative flex"
          data-tip={ShellComponents.harness_tip(member)}
          role="img"
          aria-label={ShellComponents.harness_tip(member)}
        >
          <.harness_mark harness={member.harness} />
        </span>
      </span>
      <span class="sr-only" data-word>
        {length(@council.members)} agents, {Ontic.Agents.Presence.word(@council.presence)}
      </span>
    </.nav_row>
    """
  end

  @doc """
  A fold of workers on one compact line (ontic.web.shell.req.thread_groups):
  a chevron in the mark slot, a person and their `count` where a row's name
  starts, and how many of them work, the words on hover. A waiting or stuck worker never
  folds, so the line carries no orange or red. It starts
  folded and opens on click to show its rows. The browser keeps the fold:
  LiveView leaves its open attribute alone.
  """
  attr :id, :string, required: true
  attr :count, :integer, required: true
  attr :noun, :string, default: "workers"
  attr :icon, :string, default: "hero-users-micro"
  attr :working, :integer, default: 0
  attr :size, :integer, default: 32, doc: "its rows' mark size, so the label starts on their edge"
  slot :inner_block, required: true

  def worker_fold(assigns) do
    ~H"""
    <details
      id={@id}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/fold"
      data-worker-fold
    >
      <summary class="mt-0.5 flex min-h-(--o-row) cursor-pointer list-none items-center gap-3 rounded-lg px-2.5 py-1 text-caption leading-caption text-graphite hover:bg-hover max-desk:min-h-(--o-hit) [&::-webkit-details-marker]:hidden">
        <span
          class={[
            "grid shrink-0 place-items-center text-icon",
            if(@size == 32, do: "w-(--o-av-32)", else: "w-(--o-av-40)")
          ]}
          aria-hidden="true"
        >
          <.icon
            name="hero-chevron-down-mini"
            class="size-3.5 -rotate-90 transition-transform duration-(--o-dur-quick) group-open/fold:rotate-0"
          />
        </span>
        <span class="flex min-w-0 flex-1" data-fold-label>
          <span
            class="flex items-center gap-1 text-body-sm leading-meta text-ink-2 tabular-nums"
            title={"#{@count} #{@noun}"}
          >
            <.icon name={@icon} class="size-3.5 text-icon" />
            <span class="min-w-0 truncate">
              {@count}<span class={@noun == "workers" && "sr-only"}>{" " <> @noun}</span>
            </span>
          </span>
        </span>
        <span
          :if={@working > 0}
          id={@id <> "-working"}
          class="flex shrink-0 items-center gap-1.5 tabular-nums"
          title={"#{@working} working"}
        >
          <i aria-hidden="true" class="size-1.75 rounded-round bg-live"></i>
          <span>{@working}<span class="sr-only"> working</span></span>
        </span>
      </summary>
      {render_slot(@inner_block)}
    </details>
    """
  end
end
