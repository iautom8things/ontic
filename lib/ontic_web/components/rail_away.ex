defmodule OnticWeb.RailAway do
  @moduledoc """
  What the list of `OnticWeb.Rail` and /threads leaves out, on two folded lines: Snoozed, and
  Older & settled (ontic.web.shell.req.put_away), with what the linked machines have put away
  (ontic.web.shell.req.linked_put_away). It reads the rows while a line is open, and else only
  how many there are.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1]
  import Phoenix.LiveView, only: [connected?: 1, put_private: 3, start_async: 3]

  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Remote
  alias OnticWeb.{RailList, RailPeers, RailRows}

  @folds ~w(snoozed older)

  @doc """
  Opens or folds the Snoozed or the Older line, or the pins past the fifth, on a socket that keeps
  `folds` and `settled`, as the rail and /threads do. The rows that were put
  away (ontic.web.threads.req.settle_snooze) are read only while one of the two
  is open.
  """
  @spec toggle_fold(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def toggle_fold(socket, "pins"), do: update(socket, :folds, &flip(&1, "pins"))

  def toggle_fold(socket, fold) when fold in @folds do
    socket
    |> update(:folds, &flip(&1, fold))
    |> put_settled()
    |> ask_away(true)
  end

  def toggle_fold(socket, _fold), do: socket

  defp flip(folds, fold),
    do: if(fold in folds, do: MapSet.delete(folds, fold), else: MapSet.put(folds, fold))

  defp put_settled(socket) do
    if not read_away?(socket) do
      assign(socket, :settled, nil)
    else
      rows = Enum.map(Presence.tucked(), &tucked_row/1)
      snoozed = Enum.count(rows, &(&1.tuck == :snoozed))

      assign(socket,
        settled: rows,
        tuck_counts: %{snoozed_count: snoozed, settled_count: length(rows) - snoozed}
      )
    end
  end

  @doc """
  Reads what is put away again, with each new read of the rows: the rows while
  one of the two lines is open, else only how many there are.
  """
  @spec refresh_tucked(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_tucked(socket) do
    if read_away?(socket),
      do: put_settled(socket),
      else: socket |> assign(:settled, nil) |> put_tuck_counts()
  end

  # Whether the rows put away are read: while a line is open, and under a project filter,
  # since only the rows say which project they are of.
  defp read_away?(%{assigns: assigns}) do
    Enum.any?(assigns[:folds] || [], &(&1 in @folds)) or
      (assigns[:project] != nil and assigns[:rows?] == true)
  end

  @doc """
  Reads what the linked machines have put away (ontic.web.shell.req.linked_put_away) into
  `linked_away`. While Snoozed or Older is open it asks each machine whose counts changed
  since its rows were read, off the page's process. `asked_away/2` hears that it ended.
  `again?` asks one that did not answer the last time too. Under a project filter it reads
  and asks for that project's alone.
  """
  @spec ask_away(Phoenix.LiveView.Socket.t(), boolean()) :: Phoenix.LiveView.Socket.t()
  def ask_away(socket, again? \\ false) do
    away = if connected?(socket), do: Remote.put_away(socket.assigns[:project]), else: []
    open? = read_away?(socket)

    for(
      %{ask?: ask?, failed?: failed?} = machine <- away,
      ask? or (again? and failed?),
      do: machine
    )
    |> Enum.filter(fn machine -> open? and not machine.down end)
    |> Enum.reduce(assign(socket, :linked_away, away), &ask_machine(&2, &1.instance, &1.count))
  end

  @doc "Asks the linked machine `instance` for one page more of what it has put away."
  @spec more_away(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def more_away(socket, instance) do
    case Enum.find(socket.assigns.linked_away, &(&1.instance == instance)) do
      nil -> socket
      machine -> ask_machine(socket, instance, machine.count + Remote.away_page())
    end
  end

  defp ask_machine(socket, instance, count) do
    asked = socket.private[:asked_away] || MapSet.new()
    project = socket.assigns[:project]

    if instance in asked do
      socket
    else
      socket
      |> put_private(:asked_away, MapSet.put(asked, instance))
      |> start_async({:put_away, instance}, fn ->
        Remote.ask_put_away(instance, count, project)
      end)
    end
  end

  @doc "Lets `instance` be asked again once `ask_away/2`'s call ended. Its rows come with the fleet's change."
  @spec asked_away(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def asked_away(socket, instance) do
    asked = socket.private[:asked_away] || MapSet.new()
    socket |> put_private(:asked_away, MapSet.delete(asked, instance)) |> ask_away()
  end

  @doc "The `linked_away` a list shows: under the machine filter only the `picked` one's."
  @spec shown_away([map()], String.t() | nil) :: [map()]
  def shown_away(linked, picked),
    do: for(machine <- linked, picked in [nil, machine.instance], do: machine)

  defp away_row(%{tuck: tuck} = item) do
    row = RailPeers.peer_row(item)
    row = if item.down, do: RailPeers.offline(row), else: row
    Map.merge(row, %{tuck: tuck, sub: tuck_word(item), last_active_at: away_time(item)})
  end

  # The time at the row's end: when a snooze ends, or when it was settled. A
  # settle that was not theirs can date from before its last turn.
  defp away_time(%{tuck: :snoozed, snoozed_until: until}), do: until

  defp away_time(row),
    do:
      [row.settled_at, row[:last_active_at]]
      |> Enum.filter(& &1)
      |> Enum.max(DateTime, fn -> nil end)

  defp tucked_row(thread) do
    %{
      slug: thread.slug,
      label: thread.name,
      ref: nil,
      sub: tuck_word(thread),
      path: "/chat/" <> thread.slug,
      mark: thread.mark,
      # They have seen how it ended, so it rests without a ring.
      presence: if(thread.presence == :stuck, do: :off, else: thread.presence),
      harness: thread.harness,
      count: thread.waiting,
      helpers: [],
      last_active_at: away_time(thread),
      of_project: thread.of_project,
      tuck: thread.tuck
    }
  end

  @doc """
  How many rows are put away, for the folded lines. The rail on /threads
  draws none; /threads counts them itself.
  """
  def put_tuck_counts(socket, preload \\ %{}) do
    counts =
      if connected?(socket) and Map.get(socket.assigns, :rows?, true),
        do: Map.get_lazy(preload, :tuck_counts, &Presence.tucked_counts/0),
        else: %{settled_count: 0, snoozed_count: 0}

    assign(socket, :tuck_counts, counts)
  end

  defp tuck_word(%{snoozed_until: %DateTime{} = until}),
    do: "Snoozed until " <> Ontic.Stamp.stamp(until)

  defp tuck_word(_settled), do: "Settled"

  # A settled or snoozed thread open on its page comes as the rows'
  # "settled" entry, so an opened Settled lists it. A row the groups above
  # already draw (a hold put it back) stays out of Settled.
  defp kept_rows(threads) do
    for row <- Map.get(threads, "settled", []) do
      snoozed? =
        match?(%DateTime{}, row[:snoozed_until]) and
          DateTime.compare(row.snoozed_until, DateTime.utc_now()) == :gt

      Map.merge(row, %{
        sub: tuck_word(row),
        tuck: if(snoozed?, do: :snoozed, else: :settled)
      })
    end
  end

  @doc "The rows put away with the open thread's, nil while both lines are folded. `project` keeps that project's alone."
  def settled_rows(nil, _threads, _project), do: nil

  def settled_rows(settled, threads, project) do
    listed =
      for {key, rows} <- threads,
          key != "settled",
          row <- rows,
          into: MapSet.new(),
          do: row.slug

    open = kept_rows(threads)
    settled = Enum.reject(settled, &(&1.slug in listed))
    slugs = MapSet.new(settled, & &1.slug)
    Enum.filter(settled ++ Enum.reject(open, &(&1.slug in slugs)), &RailList.of?(&1, project))
  end

  attr :prefix, :string, required: true, doc: "rail or threads, which starts each id"
  attr :aside, :map, required: true, doc: "list/2's aside"
  attr :settled, :list, default: nil, doc: "the rows put away, nil while both lines are folded"
  attr :counts, :map, default: nil, doc: "Presence.tucked_counts/1's, nil to leave them out"
  attr :linked, :list, default: [], doc: "the linked machines' `Ontic.Fleet.Remote.put_away/1`"
  attr :folds, :any, required: true
  attr :view, :atom, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :rename, :map, default: nil
  attr :size, :integer, default: 40
  attr :unfolded, :any, default: nil
  attr :selecting, :any, default: nil

  @doc """
  What is not in the list now, on two folded lines
  (ontic.web.shell.req.put_away): Snoozed, whose rows say when they come back,
  and Older & settled, which holds the settled threads and the quiet ones
  the inbox let go. What the linked machines have put away stands after this machine's,
  each machine's with its name. Each line counts
  its rows, leaves at zero, and draws no row while it is folded, not even the
  open thread's. Under All the older rows stand in the list, so the second line
  reads Settled. The rail and /threads draw it.
  """
  def put_away(assigns) do
    {snoozed, settled} = Enum.split_with(assigns.settled || [], &(&1[:tuck] == :snoozed))
    counts = assigns.counts || %{snoozed_count: 0, settled_count: 0}
    {snoozed, settled} = if assigns.counts, do: {snoozed, settled}, else: {[], []}
    read? = assigns.settled != nil
    aside = length(assigns.aside)
    there = fn tuck -> assigns.linked |> Enum.map(& &1.counts[tuck]) |> Enum.sum() end

    assigns =
      assign(assigns,
        snoozed: snoozed,
        put_down: settled,
        # A linked machine that cannot say what it has of the project says so in the fold.
        unknown?: Enum.any?(assigns.linked, & &1.unknown?),
        snoozed_count:
          there.(:snoozed) + if(read?, do: length(snoozed), else: counts.snoozed_count),
        older_count:
          aside + there.(:settled) + if(read?, do: length(settled), else: counts.settled_count),
        label: if(assigns.view == :all, do: "Settled", else: "Older & settled")
      )

    ~H"""
    <div
      :if={@snoozed_count + @older_count > 0 or @unknown?}
      id={@prefix <> "-put-away"}
      class="mt-3.5"
    >
      <section :if={@snoozed_count > 0} id={@prefix <> "-snoozed"} aria-label="Snoozed">
        <.away_toggle
          prefix={@prefix}
          fold="snoozed"
          label="Snoozed"
          count={@snoozed_count}
          open?={"snoozed" in @folds}
          target={@target}
        />
        <div :if={"snoozed" in @folds} id={@prefix <> "-snoozed-rows"}>
          <RailRows.thread_block
            :for={row <- @snoozed}
            row={row}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            selecting={@selecting}
          />
          <.linked_away
            :for={machine <- @linked}
            :if={machine.counts.snoozed > 0}
            id={"#{@prefix}-snoozed-#{machine.instance}"}
            machine={machine}
            tuck={:snoozed}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            selecting={@selecting}
          />
        </div>
      </section>
      <section :if={@older_count > 0 or @unknown?} id={@prefix <> "-older"} aria-label={@label}>
        <.away_toggle
          prefix={@prefix}
          fold="older"
          label={@label}
          count={@older_count}
          open?={"older" in @folds}
          target={@target}
        />
        <div :if={"older" in @folds} id={@prefix <> "-older-rows"}>
          <%= for entry <- @aside do %>
            <RailRows.entry
              entry={entry}
              link={@link}
              open={@open}
              target={@target}
              rename={@rename}
              size={@size}
              unfolded={@unfolded}
              selecting={@selecting}
            />
          <% end %>
          <RailRows.thread_block
            :for={row <- @put_down}
            row={row}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            selecting={@selecting}
          />
          <.linked_away
            :for={machine <- @linked}
            :if={machine.counts.settled > 0 or machine.unknown?}
            id={"#{@prefix}-older-#{machine.instance}"}
            machine={machine}
            tuck={:settled}
            link={@link}
            open={@open}
            target={@target}
            size={@size}
            selecting={@selecting}
          />
        </div>
      </section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :machine, :map, required: true
  attr :tuck, :atom, required: true
  attr :link, :any, required: true
  attr :open, :string, default: nil
  attr :target, :any, default: nil
  attr :size, :integer, default: 40
  attr :selecting, :any, default: nil

  # One linked machine's rows on a line, and a word when some are missing.
  defp linked_away(assigns) do
    %{machine: machine, tuck: tuck} = assigns
    rows = for item <- machine.rows, item.tuck == tuck, do: away_row(item)
    missing = max(machine.counts[tuck] - length(rows), 0)

    words =
      cond do
        machine.unknown? and machine.down ->
          "#{machine.instance} is out of reach. What it has put away shows once it is back."

        machine.unknown? and not machine.failed? ->
          "#{machine.instance} runs an older Ontic, which cannot list one project's threads."

        missing == 0 and not machine.unknown? ->
          nil

        machine.down ->
          "#{machine.instance} is out of reach. #{missing} more show once it is back."

        machine.failed? ->
          "#{machine.instance} did not answer. Open this again to ask once more."

        not machine.read? ->
          "Asking #{machine.instance}"

        machine.cut? ->
          "#{missing} more show only on #{machine.instance}."

        true ->
          nil
      end

    assigns =
      assign(assigns,
        rows: rows,
        words: words,
        more?: words == nil and missing > 0 and not machine.ask?
      )

    ~H"""
    <div id={@id}>
      <RailRows.thread_block
        :for={row <- @rows}
        row={row}
        link={@link}
        open={@open}
        target={@target}
        size={@size}
        selecting={@selecting}
      />
      <p :if={@words} id={@id <> "-words"} class="px-2.5 py-1.5 text-meta text-graphite">{@words}</p>
      <.button
        :if={@more?}
        id={@id <> "-more"}
        type="button"
        intent={:tertiary}
        size="xs"
        class="mt-1"
        phx-click="more_away"
        phx-value-machine={@machine.instance}
        phx-target={@target}
      >
        Show more from {@machine.instance}
      </.button>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :fold, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, required: true
  attr :open?, :boolean, required: true
  attr :target, :any, default: nil

  defp away_toggle(assigns) do
    ~H"""
    <.button
      id={"#{@prefix}-#{@fold}-toggle"}
      type="button"
      intent={:tertiary}
      size="xs"
      class="group/away w-full justify-start gap-1.5 pr-1! pl-2.5!"
      aria-expanded={to_string(@open?)}
      aria-controls={"#{@prefix}-#{@fold}-rows"}
      phx-click="toggle_fold"
      phx-value-fold={@fold}
      phx-target={@target}
    >
      <span class="min-w-0 truncate text-graphite">{@label}</span>
      <.badge tone={:quiet} id={"#{@prefix}-#{@fold}-count"}>{@count}</.badge>
      <.icon
        name="hero-chevron-right-mini"
        class="ml-auto size-4 text-icon group-aria-expanded/away:rotate-90"
      />
    </.button>
    """
  end
end
