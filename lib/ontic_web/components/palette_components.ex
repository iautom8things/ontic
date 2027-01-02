defmodule OnticWeb.PaletteComponents do
  @moduledoc false
  use OnticWeb, :live_component

  require Logger

  alias Ontic.{Attention, HostCatalog, Repos, Search, Workers}
  alias Ontic.Search.{Transcripts, Words}
  alias Ontic.Agents.{Agent, Icon}
  alias Ontic.Fleet.Copies.Retire
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Fleet.{Shown, Store}
  alias Ontic.Projects.Project
  alias Ontic.Workers.Worker

  alias OnticWeb.{
    DomainFocus,
    Glyphs,
    InstancesComponents,
    LinkedSearch,
    Nav,
    TerminalList,
    TicketComponents
  }

  alias OnticWeb.ProjectLive.Facts

  # Matches per group, Ontic.Search's default.
  @limit 12
  @fleet_limit 5

  # What waits for a yes or no also answers to the words approve and review.
  @requests [:sign_off, :allow]

  # Groups that show this many rows, then Show all: sessions repeat one
  # agent's name many times over, so they never push threads off screen.
  @linked "Messages on other machines"
  @pull_requests "Pull requests"
  @there "On other machines"
  @terminals "Open terminals"
  @capped %{"Sessions" => 5, "Messages" => 8, @linked => 8, @there => 8, @terminals => 8}

  # Reading 30 days of messages waits for a pause in the typing; the next
  # letter cancels it.
  @transcripts_pause_ms Application.compile_env(:ontic, :message_search_pause_ms, 250)

  @marks_wait_ms 4_000

  # Each task runs on its own and its groups show as it lands. The order
  # here is the order on screen, so a late group moves only what stands lowest:
  # sessions and, after them, finished workers (ontic.web.shell.req.palette_streaming).
  # Names land together, so the best one is known when the first of them
  # shows, and another machine's stand among this machine's (:fleet). Open terminals stand above
  # the names, below one that holds the exact name (`palette_groups/1`).
  @tasks [
    names: [
      {"Threads", [:threads, :fleet]},
      {"Projects", [:projects, :fleet]},
      {"Agents", [:agents]},
      {"Tickets", [:tickets]},
      {@pull_requests, [:pull_requests, :fleet]}
    ],
    terminals: [{@terminals, [:terminals]}],
    host: [{"Machines", [:machines]}, {"Skills", [:skills]}, {"MCP servers", [:mcp]}],
    facts: [{"Facts", [:facts]}],
    transcripts: [{"Messages", [:transcripts]}],
    linked: [{@linked, [:linked]}],
    sessions: [{"Sessions", [:sessions]}],
    there: [{@there, [:there]}]
  ]
  @named ["Threads", "Projects", "Agents", "Tickets", @pull_requests]
  @fleet_kinds %{
    "Threads" => [:threads, :workers],
    "Projects" => [:projects],
    @pull_requests => [:pull_requests]
  }

  def on_mount(:default, _params, session, socket) do
    search = Map.get(session, "palette_search", Search)

    {:cont,
     socket
     |> attach_hook(:palette, :handle_event, &handle_palette(&1, &2, &3, search))
     |> attach_hook(:palette_setup, :handle_params, &palette_params/3)
     |> attach_hook(:palette_setup, :handle_info, &palette_info/2)
     |> attach_hook(:palette_search, :handle_async, &palette_async/3)}
  end

  defp palette_params(params, uri, socket) do
    worker_params(params, uri, update_requests(socket))
  end

  defp worker_params(
         %{"start" => "worker"} = params,
         _uri,
         %{view: OnticWeb.WorkersLive} = socket
       ) do
    if connected?(socket),
      do: send(self(), {:palette_open_worker_setup, Map.take(params, ["ticket", "board"])})

    {:cont, socket}
  end

  defp worker_params(_params, _uri, socket), do: {:cont, socket}

  defp palette_info({:palette_open_worker_setup, params}, socket) do
    {:noreply, socket} = OnticWeb.WorkersLive.handle_event("open_setup", params, socket)
    {:halt, socket}
  end

  defp palette_info(_message, socket), do: {:cont, socket}

  @doc false
  def update_requests(socket) do
    if connected?(socket) do
      rows = socket.assigns.attention.rows
      # What waits on the owner is found under every focus.
      if rows != socket.private[:palette_requests] do
        send_update(__MODULE__, id: "palette-content", requests: rows, waiting?: rows != [])
        put_private(socket, :palette_requests, rows)
      else
        socket
      end
    else
      socket
    end
  end

  @doc false
  def refocus(socket),
    do: socket |> update_requests() |> put_private(:palette_all?, false) |> rescope()

  # Reads the words in the field again under the scope Search has now.
  defp rescope(socket) do
    send_update(__MODULE__, [id: "palette-content"] ++ scope(socket))

    case socket.private[:palette_query] do
      {query, search} ->
        {:halt, socket} = handle_palette("palette-search", %{"q" => query}, socket, search)
        socket

      nil ->
        socket
    end
  end

  # Search keeps the sidebar's focus until they search all, for this one opening.
  defp scope(socket) do
    [
      scope: Map.get(socket.assigns, :domain_focus, :all),
      wide?: socket.private[:palette_all?] == true
    ]
  end

  # A new query cancels every task of the last one, then starts one task
  # per group, each on its own connection, so a fast group shows while a
  # slow one still reads.
  defp handle_palette("palette-search", %{"q" => query}, socket, search) do
    query = String.trim(query)
    socket = put_private(socket, :palette_query, if(query != "", do: {query, search}))

    socket =
      Enum.reduce(Keyword.keys(@tasks), socket, &cancel_async(&2, {:palette_search, &1}))

    if query == "" do
      send_update(__MODULE__, id: "palette-content", search: :places)
      {:halt, socket}
    else
      # A cast: a stale catalog rescans in the background, never on this keystroke.
      Repos.ensure_fresh(60_000)
      # Cmd+K follows the domain focus (OnticWeb.DomainFocus) like the lists, and says so.
      [scope: scope, wide?: wide?] = scope(socket)
      focus = if wide?, do: :all, else: scope
      tasks = tasks(query, focus)

      send_update(__MODULE__,
        id: "palette-content",
        provider: search,
        search: {:start, query, focus, [:host | tasks]},
        group: {query, :host, {host_groups(query), []}}
      )

      {:halt,
       Enum.reduce(tasks, socket, fn task, socket ->
         page = self()
         reader = socket.id

         # Messages take a while, so what they found so far shows before the end.
         tell = fn result, note ->
           send_update(page, __MODULE__,
             id: "palette-content",
             so_far: result && {query, task, result},
             note: {query, task, note}
           )
         end

         start_async(socket, {:palette_search, task}, fn ->
           {query, run(task, search, query, focus, {tell, reader})}
         end)
       end)}
    end
  end

  defp handle_palette("palette-scope", %{"all" => all}, socket, _search) do
    {:halt, socket |> put_private(:palette_all?, all in [true, "true"]) |> rescope()}
  end

  # New thread here: beside the thread or in the project on screen, else a
  # thread of its own, as New thread starts one.
  defp handle_palette("palette-new-here", _params, socket, _search) do
    project =
      case socket.assigns do
        %{thread: %{project: %Project{} = project}} -> project
        %{project: %Project{} = project} -> project
        _elsewhere -> nil
      end

    OnticWeb.Live.Shell.start_thread(
      socket,
      if(project, do: %{"project_id" => project.id}, else: %{})
    )
  end

  # Search only ever opens a request's card. It decides nothing itself: a row
  # they reach with Down and Enter says too little to approve a call on.
  defp handle_palette("palette-review", %{"row" => id}, socket, _search) do
    case Attention.row(socket.assigns.attention, id) do
      %{} = row ->
        path = card_path(row)

        if socket.assigns.nav_active == :home,
          do: {:halt, push_patch(socket, to: path)},
          else: {:halt, push_navigate(socket, to: path)}

      _settled ->
        {:halt, put_flash(socket, :info, "That request is no longer waiting.")}
    end
  end

  defp handle_palette(_event, _params, socket, _search), do: {:cont, socket}

  defp card_path(%{source: source, data: %{hold: %{ref: ref}}}) when source != :peer,
    do: Nav.place(:home).path <> "?" <> URI.encode_query(item: ref)

  defp card_path(%{id: id}), do: Nav.place(:home).path <> "#object-" <> id

  defp palette_async(
         {:palette_search, task},
         {:ok, {query, {found, errors, %{ids: _} = hidden}}},
         socket
       ) do
    group = {query, task, {found, errors}}
    send_update(__MODULE__, id: "palette-content", group: group, hidden: {query, task, hidden})
    {:halt, socket}
  end

  defp palette_async({:palette_search, task}, {:ok, {query, {found, errors, note}}}, socket) do
    group = {query, task, {found, errors}}
    send_update(__MODULE__, id: "palette-content", group: group, note: {query, task, note})
    {:halt, socket}
  end

  defp palette_async({:palette_search, task}, {:ok, {query, result}}, socket) do
    send_update(__MODULE__, id: "palette-content", group: {query, task, result})
    {:halt, socket}
  end

  defp palette_async({:palette_search, _task}, {:exit, {:shutdown, :cancel}}, socket),
    do: {:halt, socket}

  defp palette_async({:palette_search, task}, {:exit, _reason}, socket) do
    send_update(__MODULE__, id: "palette-content", group: {:current, task, :error})
    {:halt, socket}
  end

  defp palette_async(_name, _result, socket), do: {:cont, socket}

  defp tasks(query, focus) do
    base = [:names, :facts, :sessions] ++ if(Ontic.Terminals.on?(), do: [:terminals], else: [])

    cond do
      String.length(query) < Transcripts.min_chars() -> base
      linked(focus) == [] -> base ++ [:transcripts]
      true -> base ++ [:transcripts, :linked, :there]
    end
  end

  # A space is this machine's own, so it shows no other machine's rows. A machine whose link
  # does not serve the focus never gets the words.
  defp linked({:space, _slug}), do: []

  defp linked(focus) do
    for %{allowed_domains: [_ | _] = served} = peer <- Shown.list(),
        peer.enabled or Ontic.Instances.connects?(peer),
        focus == :all or focus in served,
        do: peer
  end

  # One task's groups as `{[{key, rows}], ticket errors}`, or :error.
  defp run(:transcripts, _search, query, focus, {tell, _reader}) do
    Process.sleep(@transcripts_pause_ms)

    groups = fn hits ->
      rows = hits |> transcripts_in_focus(focus) |> Enum.map(&transcript_row(&1, query))
      {[{"Messages", rows}], []}
    end

    # Until a hit or a few seconds pass, no session below is marked before a message.
    late = System.monotonic_time(:millisecond) + @marks_wait_ms

    progress = fn found ->
      show? = found.hits != [] or System.monotonic_time(:millisecond) >= late
      tell.(if(show?, do: groups.(found.hits)), searched(found))
    end

    found = Transcripts.scan(query, transcript_domain(focus), progress: progress)
    {groups, errors} = groups.(found.hits)
    {groups, errors, searched(found)}
  rescue
    error ->
      Logger.warning("Palette transcript search failed: #{inspect(error.__struct__)}")
      :error
  end

  # Those of this machine show at once. The linked ones are asked after a pause in the typing, and
  # one that does not answer is named on /terminals.
  defp run(:terminals, _search, query, focus, {tell, _reader}) do
    here = TerminalList.here(focus)
    {groups, errors, counts} = terminal_groups(here, query)
    tell.({groups, errors}, counts)
    names = for %{name: name} <- linked(focus), do: name

    case for({name, nil} <- TerminalList.machines(), name in names, do: name) do
      [] ->
        {groups, errors, counts}

      names ->
        Process.sleep(@transcripts_pause_ms)

        there =
          names
          |> Task.async_stream(&TerminalList.there/1, max_concurrency: 8, timeout: :infinity)
          |> Enum.flat_map(fn
            {:ok, {:ok, rows}} -> Enum.filter(rows, &Fleet.in_focus?(&1.domain, focus))
            {:ok, {:error, _why}} -> []
          end)

        terminal_groups(here ++ there, query)
    end
  rescue
    error ->
      Logger.warning("Palette search of terminals failed: #{inspect(error.__struct__)}")
      :error
  end

  # Each machine searches its own messages, and one that cannot is named. It
  # waits twice as long for a pause, since every search is work over there.
  defp run(:linked, _search, query, focus, page) do
    Process.sleep(2 * @transcripts_pause_ms)
    focus |> linked() |> Enum.map(&{&1, nil}) |> ask(query, focus, page)
  rescue
    error ->
      Logger.warning("Palette search of linked machines failed: #{inspect(error.__struct__)}")
      :error
  end

  # The agents, tickets, facts and sessions of the linked machines, one question to each. They
  # stand below all else, so a late answer moves nothing.
  defp run(:there, _search, query, focus, _page) do
    Process.sleep(2 * @transcripts_pause_ms)
    {rows, silent} = focus |> linked() |> Enum.map(& &1.name) |> LinkedSearch.read(query, focus)
    {[{@there, Enum.map(rows, &there_row(&1, focus))}], [], {Enum.join(silent, " "), true}}
  rescue
    error ->
      Logger.warning("Palette search on linked machines failed: #{inspect(error.__struct__)}")
      :error
  end

  defp run(task, search, query, focus, _page) do
    search_groups(@tasks[task], search, query, focus, @limit)
  end

  # The word terminals finds them all. One found by its title comes first, and then what waits.
  defp terminal_groups(rows, query) do
    words = Words.new(query)

    found =
      for row <- rows,
          row.state != :ended,
          Words.match("Terminals " <> TerminalList.words(row), words),
          do: row

    order = &Enum.find_index(~w(password command running agent idle silent)a, fn s -> s == &1 end)
    found = Enum.sort_by(found, &{Words.match(&1.title, words) == nil, order.(&1.state)})
    {[{@terminals, Enum.map(found, &terminal_row(&1, words))}], [], TerminalList.counts(rows)}
  end

  # What the program or the folder matched stands in the row, else whose terminal it is.
  defp terminal_row(row, words) do
    named? =
      Words.match("Terminals " <> Enum.join([row.title, row.who, row.instance], " "), words)

    command = !named? && Enum.find([row.program, row.folder], &Words.match(&1, words))

    %{
      remote_id: TerminalList.key(row),
      label: row.title,
      icon: Nav.place(:terminals).icon,
      path: TerminalList.path(row),
      instance: row.instance,
      detail: Ontic.Paths.condense(command || nil) || row.who,
      lamp: TerminalList.lamp(row)
    }
  end

  # A machine answers for as far as it came in one call, so those with more to read
  # are asked again until all of it was read.
  defp ask(peers, query, focus, {tell, reader} = page) do
    peers =
      peers
      |> Task.async_stream(
        fn {peer, sofar} -> {peer, read_on(peer, sofar, query, focus, reader)} end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, answer} -> answer end)

    {groups, errors, note} = result = linked_groups(peers, query)

    if Enum.any?(peers, &match?({_peer, {:ok, %{next: next}}} when next != nil, &1)) do
      tell.({groups, errors}, note)
      ask(peers, query, focus, page)
    else
      result
    end
  end

  defp read_on(peer, nil, query, focus, reader),
    do: linked_messages(peer, query, focus, reader: reader)

  defp read_on(peer, {:ok, %{next: next} = sofar}, query, focus, reader) when next != nil do
    case linked_messages(peer, query, focus, from: next, reader: reader) do
      {:ok, found} -> {:ok, add(sofar, found)}
      # The link went away. What was found stays, and the rest counts as not read.
      {:error, _reason} -> {:ok, %{sofar | next: nil}}
    end
  end

  defp read_on(_peer, answer, _query, _focus, _reader), do: answer

  # A call that came no further helped the next one, which finds the file in memory.
  # After three of them the conversation is passed over.
  defp add(sofar, found) do
    stuck = if found.next == sofar.next, do: Map.get(sofar, :stuck, 0) + 1, else: 0
    skip? = found.next != nil and stuck == 3

    %{
      hits: Enum.uniq_by(sofar.hits ++ found.hits, & &1.path),
      left: found.left,
      failed: sofar.failed + found.failed + if(skip?, do: 1, else: 0),
      next: if(skip?, do: found.next + 1, else: found.next),
      stuck: if(skip?, do: 0, else: stuck)
    }
  end

  defp linked_groups(peers, query) do
    answers = for {peer, answer} <- peers, do: {peer.name, answer}

    rows =
      for({_name, {:ok, found}} <- answers, hit <- found.hits, do: hit)
      |> Enum.sort_by(&(&1.at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})
      |> Enum.sort_by(&(not &1.whole))
      |> Enum.map(&linked_row(&1, query))

    {[{@linked, rows}], [], searched_linked(answers)}
  end

  # These tasks are linked to the page, so one that raises would take it down.
  defp linked_messages(peer, query, focus, opts) do
    Fleet.search_messages(peer, query, focus, opts)
  rescue
    error ->
      Logger.warning("Message search on #{peer.name} failed: #{inspect(error.__struct__)}")
      {:error, :failed}
  end

  defp search_groups(groups, search, query, focus, size) do
    fleet_size = size - @limit + @fleet_limit
    keys = groups |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()
    {visible, hidden} = focused_matches(search, query, keys, focus, size, fleet_size, 1)
    used = used_at(visible)
    old = Search.old_workers(for %Worker{} = worker <- visible[:threads] || [], do: worker)

    found =
      for {label, keys} <- groups do
        pages = for key <- keys, do: page(key, label, visible, query, focus, size, fleet_size)
        rows = pages |> Enum.flat_map(&elem(&1, 0)) |> best_first(label, query, used, old)
        {label, with_more(rows, label, size, Enum.any?(pages, &elem(&1, 1)))}
      end

    {found, Map.get(visible, :ticket_errors, []), Map.put(hidden, :keys, keys)}
  rescue
    error ->
      Logger.warning("Palette search failed: #{inspect(error.__struct__)}")
      :error
  end

  # The name itself first, whatever machine it is on, then names with the words
  # whole, then those where one starts a word (`Search.rank/2`); what was used
  # last leads among equals. What matched by other text keeps the order its
  # search gave it. A worker that ended a day ago or more goes to the last group,
  # without its branch, unless its name is typed whole.
  defp best_first(rows, label, query, used, old) when label in @named do
    words = Words.new(query)

    rows
    |> Enum.map(
      &if(&1[:old] || MapSet.member?(old, &1[:worker_id]),
        do: &1 |> Map.put(:old, true) |> Map.delete(:worktree),
        else: &1
      )
    )
    |> Enum.map(fn row ->
      rank = min(name_rank(row, words), Search.rank(row[:ref], words))
      at = row[:used] || used[row[:used_id]]
      row = Map.put(row, :last?, row[:old] == true and rank > 0)
      {{row.last?, rank, if(rank < 5 and at, do: -DateTime.to_unix(at), else: 0)}, row}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp best_first(rows, _label, _query, _used, _old), do: rows

  # A pull request goes by its number too.
  defp name_rank(row, words),
    do: [row.label | row[:names] || []] |> Enum.map(&Search.rank(&1, words)) |> Enum.min()

  defp used_at(visible) do
    threads = visible[:threads] || []
    agents = for %Agent{id: id} <- threads ++ (visible[:agents] || []), uniq: true, do: id
    ids = for %{thread: %{id: id}} <- threads, do: id
    if ids == [] and agents == [], do: %{}, else: Search.used_at(ids, agents)
  end

  # A full raw page can hide every match in the current domain. Widen
  # the read until we see a visible next row or exhaust that source.
  defp focused_matches(search, query, keys, focus, size, fleet_size, factor) do
    limit = size * factor + 1
    fleet_limit = fleet_size * factor + 1
    raw = search.search(query, only: keys, limit: limit, fleet_limit: fleet_limit)
    {visible, hidden} = in_focus(raw, focus)

    incomplete? =
      Enum.any?(raw, fn
        {:fleet, fleet} ->
          Enum.any?(fleet, fn {key, items} ->
            length(items) == fleet_limit and length(visible.fleet[key]) <= fleet_size
          end)

        {:ticket_errors, _} ->
          false

        {key, items} ->
          length(items) == limit and length(visible[key]) <= size
      end)

    if incomplete? do
      focused_matches(search, query, keys, focus, size, fleet_size, factor * 2)
    else
      # A source read up to its limit may hold more than was counted.
      full =
        for {key, items} <- raw,
            if(key == :fleet,
              do: Enum.any?(items, fn {_kind, items} -> length(items) == fleet_limit end),
              else: length(items) == limit
            ),
            do: key

      {visible, %{ids: hidden, full: full}}
    end
  end

  defp page(:fleet, label, visible, _, _, _, limit) do
    fleet = Map.take(visible[:fleet] || %{}, @fleet_kinds[label])
    more? = Enum.any?(fleet, fn {_, entries} -> length(entries) > limit end)
    shown = Map.new(fleet, fn {key, entries} -> {key, Enum.take(entries, limit)} end)
    {fleet_rows(shown), more?}
  end

  defp page(key, _label, visible, query, focus, size, _) do
    entries = kind_results(visible, key)
    {rows(key, %{key => Enum.take(entries, size)}, query, focus), length(entries) > size}
  end

  defp with_more([], _, _, _), do: []
  defp with_more(rows, _, _, false), do: rows

  defp with_more(rows, label, size, true) do
    rows ++
      [
        %{
          label: "Show more",
          icon: "hero-chevron-down-mini",
          action: "more",
          group: label,
          size: size
        }
      ]
  end

  defp rows(:facts, matches, query, focus) do
    glyphs = Facts.glyphs()
    labels = Facts.labels()
    Enum.map(Map.get(matches, :facts, []), &fact_result(&1, labels, glyphs, query, focus))
  end

  defp rows(key, matches, _query, focus) do
    matches
    |> kind_results(key)
    |> Enum.map(&(key |> result(&1) |> unfocused(focus)))
  end

  # A domain tag says which domain a row is in; under a focus every row
  # shares one, so the tag goes.
  defp unfocused(row, :all), do: row
  defp unfocused(row, _focus), do: Map.delete(row, :domain)

  defp transcript_domain(:all), do: nil

  defp transcript_domain(focus),
    do: DomainFocus.wall(focus) |> then(&if(&1 == :all, do: nil, else: &1))

  # SQL already kept the focus's domain; a space narrows further by project.
  defp transcripts_in_focus(hits, :all), do: hits

  defp transcripts_in_focus(hits, focus) do
    lookup = DomainFocus.lookup(focus: focus)
    Enum.filter(hits, &DomainFocus.matches?(DomainFocus.domain_of(&1, lookup), focus))
  end

  # How far the message search went as `{line, all read?}`, so no match never reads
  # as never said.
  defp searched(%{left: left, failed: failed}) do
    text = "Messages of the last #{Transcripts.days()} days on this machine."
    {Enum.join([text | unread(left, failed, "")], " "), left + failed == 0}
  end

  # A machine that answered in full goes without saying.
  defp searched_linked(answers) do
    lines =
      Enum.flat_map(answers, fn
        {name, {:ok, %{left: left, failed: failed}}} ->
          unread(left, failed, " on #{name}")

        {name, {:error, :updating}} ->
          ["#{name} needs an update before its messages can be searched."]

        {name, {:error, :offline}} ->
          ["#{name} is out of reach, so its messages were not searched."]

        {name, {:error, :timeout}} ->
          ["#{name} did not answer in time, so its messages were not searched."]

        {name, {:error, {:refused, why}}} ->
          ["Messages on #{name} could not be searched. #{why}"]

        {name, {:error, _reason}} ->
          ["Messages on #{name} could not be searched."]
      end)

    all? = Enum.all?(answers, &(not match?({_, {:ok, %{left: l, failed: f}}} when l + f > 0, &1)))
    {Enum.join(lines, " "), all?}
  end

  defp unread(left, failed, where) do
    for {n, one, many} <- [
          {left, "is not read yet", "are not read yet"},
          {failed, "could not be read", "could not be read"}
        ],
        n > 0 do
      if n == 1,
        do: "One conversation#{where} #{one}.",
        else: "#{n} conversations#{where} #{many}."
    end
  end

  # A hit is named as the rail names its thread, with the agent before what it said.
  defp transcript_row(hit, query) do
    {name, agent} = Transcripts.names(hit)

    %{
      label: name,
      path: hit.path,
      mark: transcript_mark(hit),
      said_by: agent != name && agent,
      snippet: said(hit.snippet, query),
      time: hit.at && Ontic.Stamp.stamp(hit.at),
      preview: said_preview(hit, name, agent, hit.project && hit.project.name, query)
    }
  end

  defp there_row(found, focus) do
    row = %{
      remote_id: "#{found.kind}-#{found.instance}-#{found.id}",
      instance: found.instance,
      label: found.label,
      path: found.path
    }

    # What a row with the same words as another one says on a phone.
    what = found.kind |> to_string() |> String.capitalize()
    row = Map.put(row, :what, what)
    row = if focus == :all, do: Map.put(row, :domain, found.domain), else: row

    case found.kind do
      :agent ->
        Map.merge(row, %{mark: Icon.mark_for(found.agent), detail: kind(what, found.project)})

      :ticket ->
        Map.merge(row, %{glyph: :ticket, ref: found.id, board: %{name: found.board}})

      :fact ->
        Map.merge(row, %{glyph: :note, detail: kind(what, found.project)})

      :session ->
        Map.merge(row, %{harness: found.harness, detail: what})
    end
  end

  defp kind(word, nil), do: word
  defp kind(word, project), do: "#{word} in #{project}"

  defp linked_row(hit, query) do
    %{
      label: hit.name,
      path: hit.path,
      mark: hit.mark || :unknown,
      instance: hit.instance,
      said_by: hit.agent != hit.name && hit.agent,
      snippet: said(hit.snippet, query),
      time: hit.at && Ontic.Stamp.stamp(hit.at),
      preview: said_preview(hit, hit.name, hit.agent, hit.project, query)
    }
  end

  # What the row shows of itself before it is opened (ontic.web.shell.req.palette_preview).
  defp said_preview(hit, name, agent, project, query) do
    %{
      instance: hit[:instance],
      project: project,
      place: hit.turn && "Turn #{hit.turn}",
      title: name,
      asked: hit.asked && plain(hit.asked),
      by: if(hit.by == :person, do: "You", else: agent),
      text: hit.text |> plain() |> Words.snippet(query),
      open:
        cond do
          hit[:opens?] == false -> nil
          hit.turn -> "Jump to turn #{hit.turn}"
          true -> "Open"
        end
    }
  end

  defp pull_request_preview(pull_request) do
    project = pull_request.project && pull_request.project.name

    %{
      instance: pull_request[:instance],
      project: project || pull_request[:project_slug],
      place: "##{pull_request.pr_number}",
      title: pull_request.title || pull_request.ref,
      facts:
        [pull_request.title && pull_request.ref, pull_request.head_ref] ++
          states(pull_request) ++ watched_by(pull_request[:watched_by]),
      open: "Open ##{pull_request.pr_number}"
    }
  end

  defp states(%{status: :merged}), do: ["Merged"]
  defp states(%{status: :closed}), do: ["Closed"]

  defp states(pull_request) do
    [
      if(pull_request.status == :stopped, do: "Not watched any more", else: "Open"),
      case pull_request.checks_state do
        :success -> "Checks passed"
        :failure -> "Checks failed"
        :pending -> "Checks are running"
        nil -> nil
      end,
      case pull_request.review_state do
        :approved -> "Approved"
        :changes_requested -> "Changes requested"
        :review_required -> "Waits for a review"
        nil -> nil
      end,
      pull_request.mergeable == :conflicting && "Has conflicts"
    ]
  end

  defp watched_by([_ | _] = names), do: ["Watched by " <> Enum.join(names, ", ")]
  defp watched_by(_unknown), do: []

  defp said(snippet, query), do: snippet |> plain() |> Words.snippet(query) |> near()

  defp plain(text), do: String.replace(text, ~r/\*\*|`/, "")

  # A row is short, so only the last words before the match stay.
  defp near([{before, false} | [_match | _] = rest]) when byte_size(before) > 12 do
    [_cut | words] = before |> String.slice(-12..-1//1) |> String.split(" ", parts: 2)
    [{"…" <> List.first(words, ""), false} | rest]
  end

  defp near(parts), do: parts

  defp transcript_mark(%{worker: %Worker{} = worker}), do: Icon.mark_for(worker)
  defp transcript_mark(%{agent: %Agent{} = agent}), do: Icon.mark_for(agent)
  defp transcript_mark(_hit), do: :unknown

  # The other machines' matches, read from their snapshots: their agents
  # and workers open the machine, their projects the project's read-only
  # page. Each row wears the machine's tag.
  defp fleet_rows(fleet) do
    Enum.map(
      fleet[:threads] || [],
      &fleet_row(&1, "thread", %{
        label: &1.label,
        mark: &1.mark || :unknown,
        used: &1.last_active_at
      })
    ) ++
      Enum.map(
        fleet[:workers] || [],
        &fleet_row(&1, "worker", %{
          label: worker_name(&1.title, &1.ref),
          ref: &1.ref,
          old: &1[:old],
          mark: &1.mark,
          used: &1.at
        })
      ) ++
      Enum.map(
        fleet[:projects] || [],
        &fleet_row(&1, "project", %{label: &1.name, glyph: :project})
      ) ++
      Enum.map(fleet[:pull_requests] || [], fn pull_request ->
        row = result(:pull_requests, pull_request)
        Map.merge(row, fleet_row(pull_request, "pull-request", %{tag: row.tag}))
      end)
  end

  defp fleet_row(item, kind, row) do
    Map.merge(row, %{
      remote_id: kind <> "-" <> item.key,
      instance: item.instance,
      tag: if(item[:down], do: "Offline", else: row[:tag]),
      path: item[:path] || Ontic.Fleet.Remote.thread_path(item.instance)
    })
  end

  # What shows under `focus`, and the ids of what it hides.
  defp in_focus(matches, :all), do: {matches, MapSet.new()}

  defp in_focus(matches, focus) do
    lookup = DomainFocus.lookup(focus: focus, boards: Map.get(matches, :tickets, []) != [])
    domain = &DomainFocus.domain_of(&1, lookup)
    served = Ontic.Instances.local_domains()

    Enum.reduce(matches, {matches, MapSet.new()}, fn
      {:fleet, fleet}, acc ->
        Enum.reduce(fleet, acc, fn {kind, items}, {shown, hidden} ->
          {kept, left} =
            Enum.split_with(items, &Ontic.Fleet.Remote.in_focus?(&1.domain, focus))

          ids =
            for item <- left,
                item.domain in served and item.domain in linked_domains(item.instance),
                do: {kind, item.key}

          {put_in(shown, [:fleet, kind], kept), MapSet.union(hidden, MapSet.new(ids))}
        end)

      {:ticket_errors, _errors}, acc ->
        acc

      {kind, results}, {shown, hidden} when is_list(results) ->
        {kept, left} = Enum.split_with(results, &DomainFocus.matches?(domain.(&1), focus))
        ids = for item <- left, side(domain.(item)) in served, id = match_id(item), do: id
        {Map.put(shown, kind, kept), MapSet.union(hidden, MapSet.new(ids))}

      _other, acc ->
        acc
    end)
  end

  # Only what this machine serves, and the link to another one, is ever counted, so a
  # machine for work alone hints at nothing personal.
  defp linked_domains(instance) do
    case Shown.get(instance) do
      %{allowed_domains: domains} -> domains
      nil -> []
    end
  end

  defp side({:outside, domain}), do: domain
  defp side(domain), do: domain

  # An agent stands in two groups and counts once. A session counts through its agent,
  # project or worker, which is how a search finds it.
  defp match_id(%{session: %Ontic.Sessions.Session{}}), do: nil
  defp match_id(%{thread: %{id: id}}), do: {:thread, id}
  defp match_id(%kind{id: id}), do: {kind, id}
  defp match_id(%{repo_key: key}), do: {:repo, key}
  defp match_id(%{pr_number: _number, id: id}), do: {:pull_request, id}
  defp match_id({%Ontic.Ontology.Fact{id: id}, _project}), do: {:fact, id}
  defp match_id({%{path: path}, %{"id" => id}}), do: {path, id}

  # Tracked projects lead, then the local repos no project tracks yet.
  defp kind_results(matches, :projects),
    do: Map.get(matches, :projects, []) ++ Map.get(matches, :repos, [])

  defp kind_results(matches, kind), do: Map.get(matches, kind, [])

  @doc """
  The Machines, Skills and MCP servers groups for `query`: up to 5 each of
  the peers in `Ontic.Fleet.Store` and of the shared skills and mcpd mounts
  here and on the linked machines, read from their tables in the page's
  process, the best name first (`Ontic.Search.rank/2`). A machine opens its
  drawer on /instances' Machines tab, a skill or a mount its drawer on its own
  tab. What only a linked machine has opens that machine's drawer.
  """
  @spec host_groups(String.t()) :: [{String.t(), [map()]}]
  def host_groups(query), do: host_groups(query, 5)

  defp host_groups(query, limit) do
    host = HostCatalog.snapshot()
    peers = Store.list()
    words = Words.new(query)

    [
      {"Machines", peers, "machines", "hero-computer-desktop-mini"},
      {"Skills", host.skills ++ only_there(peers, :skills, host.skills), "skills",
       "hero-puzzle-piece-mini"},
      {"MCP servers", host.mounts ++ only_there(peers, :mounts, host.mounts), "mcp",
       "hero-server-stack-mini"}
    ]
    |> Enum.map(fn {label, entries, tab, icon} ->
      rows =
        entries
        |> Enum.filter(&Words.match(&1.name, words))
        |> Enum.sort_by(&{Search.rank(&1.name, words), &1.name})
        |> Enum.take(limit + 1)
        |> Enum.map(&host_row(&1, tab, icon))

      {label, with_more(Enum.take(rows, limit), label, limit, length(rows) > limit)}
    end)
    |> Enum.reject(fn {_label, rows} -> rows == [] end)
  end

  # The skills or mounts that a linked machine reports and this one lacks.
  defp only_there(peers, kind, here) do
    here = MapSet.new(here, & &1.name)

    for peer <- peers,
        {:reporting, names} <- [Fleet.catalog(peer, kind)],
        name <- Enum.uniq(names),
        name not in here,
        do: %{name: name, instance: peer.name}
  end

  # The linked machines that say nothing of their skills or MCP servers now.
  defp without_catalog do
    for %{enabled: true} = peer <- Shown.list(),
        Enum.any?([:skills, :mounts], &(not match?({:reporting, _}, Fleet.catalog(peer, &1)))),
        do: peer.name
  end

  defp host_row(%{instance: machine, name: name}, _tab, icon) do
    %{
      label: name,
      icon: icon,
      instance: machine,
      remote_id: "#{machine}-#{name}",
      path: InstancesComponents.tab_path("machines", machine)
    }
  end

  defp host_row(entry, tab, icon) do
    row = %{label: entry.name, icon: icon, path: InstancesComponents.tab_path(tab, entry.name)}

    case entry do
      %{enabled: false} -> Map.put(row, :tag, InstancesComponents.status_word(entry))
      %{status: :offline} -> Map.put(row, :tag, InstancesComponents.status_word(entry))
      _skill_or_mount -> row
    end
  end

  # A fact wears its subject's kind glyph and its statement with the
  # query marked. The statement leads with the subject, so line 2 names
  # only the project.
  defp fact_result({fact, project}, labels, glyphs, query, focus) do
    subject = if match?(%Ontic.Ontology.Node{}, fact.subject), do: fact.subject
    label = Facts.statement(fact, labels)

    %{
      label: label,
      marked: Words.snippet(label, query),
      path: ~p"/projects/#{project.slug}?#{[fact: fact.ref]}",
      glyph: (subject && glyphs[subject.kind_key]) || :note,
      snippet: Words.snippet(project.name, query),
      domain: focus == :all && project.domain
    }
  end

  defp result(kind, %Agent{} = agent) when kind in [:threads, :agents] do
    path = if kind == :threads, do: ~p"/chat/#{agent.slug}", else: ~p"/agents/#{agent.slug}"
    %{label: agent.name, path: path, mark: Icon.mark_for(agent), used_id: agent.id}
  end

  # A thread reads as the rail names it; a plain or standalone thread has
  # no project to tag, and a plain one wears its harness's mark alone, as
  # its rail row does.
  defp result(:threads, %{thread: thread, agent: agent, project: project}) do
    %{
      label: Ontic.Threads.label(thread, agent.name),
      path: ~p"/chat/#{thread.id}",
      mark: if(agent.slug != Ontic.Threads.plain_slug(), do: Icon.mark_for(agent)),
      harness: thread.harness,
      used_id: thread.id,
      tag: project && project.name,
      worktree: thread.worktree_branch
    }
  end

  defp result(:threads, %Worker{} = worker) do
    %{
      label: worker_name(worker.title, worker.ticket_ref),
      ref: worker.ticket_ref,
      worker_id: worker.id,
      path: ~p"/chat/#{worker.ticket_ref}",
      mark: Icon.mark_for(worker),
      used: worker.started_at || worker.inserted_at,
      tag: worker.stage == :merged && Workers.stage_label(:merged),
      worktree: worker_branch(worker)
    }
  end

  defp result(:projects, %Project{} = project),
    do: %{label: project.name, path: ~p"/projects/#{project.slug}", glyph: :project}

  defp result(:projects, %{repo_key: key} = repo) do
    %{
      label: repo.display_name,
      path: ~p"/projects?#{[repo: key]}",
      # The repo mark /projects and the repo sheet draw, so it reads apart from a tracked project.
      glyph: :ticket,
      domain: repo.domain,
      tag: "Repo"
    }
  end

  defp result(:tickets, {board, ticket}) do
    %{
      label: TicketComponents.ticket_title(ticket),
      ref: ticket["id"],
      board: board,
      path: TicketComponents.ticket_index_path(%{}, {board.slug, ticket["id"]}),
      glyph: :ticket
    }
  end

  defp result(:pull_requests, pull_request) do
    %{
      label: pull_request.title || pull_request.ref,
      names: pull_request.names,
      detail: pull_request.title && pull_request.ref,
      path: pull_request.path,
      icon: Nav.place(:prs).icon,
      used: pull_request.used,
      tag: ended_tag(pull_request.status),
      preview: pull_request_preview(pull_request)
    }
  end

  defp result(:sessions, %{session: session, agent: agent, worker: worker}) do
    name = (worker && worker.title) || (agent && agent.name)
    time = Ontic.Stamp.stamp(session.started_at || session.inserted_at)

    %{
      label: if(name, do: "#{name}, #{time}", else: time),
      path: ~p"/sessions/#{session.id}",
      harness: session.harness
    }
  end

  defp ended_tag(:merged), do: "Merged"
  defp ended_tag(:closed), do: "Closed"
  defp ended_tag(_open_or_not_watched), do: nil

  # A brief's worker with no title goes by the words of its ref,
  # adhoc-<words>-<4 hex>.
  defp worker_name(title, ref) when title in [nil, "", ref] do
    case Regex.run(~r/\Aadhoc-(.+)-[0-9a-f]{4}\z/, ref) do
      [_, words] -> words |> String.replace("-", " ") |> String.capitalize()
      nil -> ref
    end
  end

  defp worker_name(title, _ref), do: title

  # A worker's branch is its ticket ref (`Ontic.Workers` makes it with that
  # name), shown only while its worktree is there and its title is not the
  # ref already.
  defp worker_branch(%Worker{worktree: "/" <> _, worktree_removed_at: nil, title: "" <> _} = w),
    do: w.ticket_ref

  defp worker_branch(_worker), do: nil

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         query: nil,
         focus: :all,
         scope: DomainFocus.get(),
         wide?: false,
         hidden: %{},
         pending: [],
         results: %{},
         notes: %{},
         requests: [],
         ctx: nil,
         expanded: MapSet.new()
       )}

  # `search` starts or clears a query; `group` is one task's result, kept
  # only while its query is still the one in the field.
  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket =
      socket
      |> assign(Map.drop(assigns, [:search, :group, :so_far, :note, :hidden]))
      |> start(assigns[:search])
      |> so_far(assigns[:so_far])
      |> landed(assigns[:group])
      |> noted(assigns[:note])
      |> hid(assigns[:hidden])

    {:ok, socket}
  end

  # What the scope hid from one search. The next page of a group adds to it.
  defp hid(%{assigns: %{query: query}} = socket, {query, task, %{ids: ids} = new}) do
    update(socket, :hidden, fn hidden ->
      old = Map.get(hidden, task, %{ids: MapSet.new(), full: []})
      full = Enum.uniq((old.full -- new.keys) ++ new.full)
      Map.put(hidden, task, %{ids: MapSet.union(old.ids, ids), full: full})
    end)
  end

  defp hid(socket, _none_or_stale), do: socket

  # How far one search went, kept with the query it belongs to.
  defp noted(%{assigns: %{query: query}} = socket, {query, task, note}),
    do: update(socket, :notes, &Map.put(&1, task, note))

  defp noted(socket, _none_or_stale), do: socket

  defp start(socket, nil), do: socket

  defp start(socket, :places), do: start(socket, {:start, nil, :all, []})

  defp start(socket, {:start, query, focus, tasks}) do
    socket =
      Enum.reduce(socket.assigns.pending, socket, fn
        {:more, _} = task, acc -> cancel_async(acc, task)
        _, acc -> acc
      end)

    assign(socket,
      query: query,
      focus: focus,
      pending: tasks,
      results: %{},
      notes: %{},
      hidden: %{},
      expanded: MapSet.new(),
      # A menu they opened on a row of the browser's own stays while its search starts.
      ctx: query && socket.assigns.ctx,
      more_failed: false
    )
  end

  # What a task found before its end. It stays pending.
  defp so_far(%{assigns: %{query: query}} = socket, {query, task, result}),
    do: update(socket, :results, &Map.put(&1, task, result))

  defp so_far(socket, _none_or_stale), do: socket

  defp landed(socket, {query, task, result}) when query in [:current, socket.assigns.query] do
    socket
    |> update(:results, &Map.put(&1, task, result))
    |> update(:pending, &List.delete(&1, task))
  end

  defp landed(socket, _stale), do: socket

  # Show all opens a capped group in place; the palette stays open.
  @impl Phoenix.LiveComponent
  def handle_event("show_all", %{"group" => group}, socket),
    do: {:noreply, update(socket, :expanded, &MapSet.put(&1, group))}

  def handle_event("more", %{"group" => label}, socket) do
    %{query: query, results: results, focus: focus} = socket.assigns
    provider = socket.assigns[:provider] || Search

    next =
      for {task, keys} <- @tasks,
          {groups, _} <- [results[task]],
          {^label, rows} <- groups,
          %{action: "more", size: size} <- rows,
          do: {task, List.keyfind!(keys, label, 0), size + @limit}

    case next do
      [{task, group, size}] ->
        {:noreply,
         socket
         |> assign(:more_failed, false)
         |> update(:expanded, &MapSet.put(&1, label))
         |> update(:pending, &Enum.uniq([{:more, label} | &1]))
         |> start_async({:more, label}, fn ->
           result =
             if task == :host do
               {host_groups(query, size), [], nil}
             else
               search_groups([group], provider, query, focus, size)
             end

           {query, focus, task, result}
         end)}

      [] ->
        {:noreply, socket}
    end
  end

  def handle_event("ctx_open", %{"row" => id} = params, socket) do
    assigns = socket.assigns

    sections =
      [{"Places", places()}] ++
        palette_groups(assigns) ++
        [{"Waiting", requests(assigns)}, {"Here", here(assigns)}, {"Actions", actions()}]

    row =
      drawn_there(params) ||
        Enum.find_value(sections, fn {group, rows} ->
          rows
          |> Enum.with_index()
          |> Enum.find_value(fn {row, index} ->
            if palette_id(group, row, index) == id, do: row
          end)
        end)

    ctx =
      case row do
        %{path: path, label: label} ->
          row_context(params, label, [
            %{
              label: "Open " <> label,
              icon: "hero-arrow-right-mini",
              navigate: path,
              shortcut: "↵"
            },
            %{label: "Copy link", icon: "hero-link-mini", copy: path, copy_here: true}
          ])

        %{action: action, label: label} when action != "snap" ->
          row_context(params, label, [
            %{
              label: label,
              icon: row[:icon],
              on_pick: palette_command(row, assigns.myself),
              shortcut: "↵"
            }
          ])

        %{action: "snap", label: label} ->
          row_context(params, label, [
            %{label: "Copy title", icon: "hero-document-duplicate-mini", copy: label}
          ])

        _ ->
          nil
      end

    {:noreply, assign(socket, :ctx, ctx)}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  # A thread of the sidebar that the browser listed before the server had answered.
  defp drawn_there(
         %{"row" => "palette-local-thread-" <> _, "path" => "/" <> _, "label" => label} = params
       )
       when is_binary(label),
       do: %{path: params["path"], label: label}

  defp drawn_there(_params), do: nil

  @impl Phoenix.LiveComponent
  def handle_async(
        {:more, label} = request,
        {:ok, {query, focus, task, {found, errors, hidden}}},
        socket
      )
      when query == socket.assigns.query and focus == socket.assigns.focus and
             is_map_key(socket.assigns.results, task) do
    {groups, _} = socket.assigns.results[task]
    rows = List.keyfind(found, label, 0, {label, []})
    socket = update(socket, :pending, &List.delete(&1, request)) |> hid({query, task, hidden})
    {:noreply, landed(socket, {query, task, {List.keyreplace(groups, label, 0, rows), errors}})}
  end

  def handle_async({:more, _} = request, _, socket) do
    if request in socket.assigns.pending do
      {:noreply,
       socket |> assign(:more_failed, true) |> update(:pending, &List.delete(&1, request))}
    else
      {:noreply, socket}
    end
  end

  # The group that holds the name itself leads, once every name has landed, and
  # old finished workers stand below all else.
  defp palette_groups(assigns) do
    words = Words.new(assigns.query || "")

    groups =
      for {task, _groups} <- @tasks,
          {found, _errors} <- [assigns.results[task]],
          {label, rows} <- found,
          rows != [],
          do: {task, label, capped(label, rows, assigns.expanded)}

    {names, rest} = Enum.split_with(groups, &(elem(&1, 0) in [:names, :host]))
    {names, finished} = finished_workers(names)
    exact? = fn {_, _, rows} -> Enum.any?(rows, &(name_rank(&1, words) == 0)) end
    {terminals, rest} = Enum.split_with(rest, &(elem(&1, 0) == :terminals))
    {exact, names} = Enum.split_with(names, exact?)
    groups = exact ++ terminals ++ names ++ rest
    {there, groups} = Enum.split_with(groups, &(elem(&1, 0) == :there))
    drawn = &for({_, label, rows} <- &1, do: {label, rows})
    drawn.(groups) ++ finished ++ drawn.(there)
  end

  # The next page of Threads is mostly theirs, so its Show more goes along.
  defp finished_workers(names) do
    case List.keytake(names, "Threads", 1) do
      {{task, "Threads", rows}, rest} ->
        case Enum.split_while(rows, &(not Map.get(&1, :last?, false))) do
          {_all, []} -> {names, []}
          {[], finished} -> {rest, [{"Finished workers", finished}]}
          {rows, finished} -> {[{task, "Threads", rows} | rest], [{"Finished workers", finished}]}
        end

      nil ->
        {names, []}
    end
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:scope, fn -> :all end)
      |> assign_new(:wide?, fn -> false end)
      |> assign_new(:hidden, fn -> %{} end)

    places = places()
    results = assigns.results

    notes = for task <- [:transcripts, :linked, :there], note = assigns[:notes][task], do: note
    narrow? = assigns.scope != :all and not assigns.wide?

    said? = :transcripts in assigns.pending or is_map_key(results, :transcripts)

    lines =
      for({text, _all?} <- notes, text != "", do: text) ++
        if(narrow? and said? and elsewhere?(assigns.scope),
          do: ["Messages #{elsewhere(assigns.scope)} were not searched."],
          else: []
        )

    groups = palette_groups(assigns)
    labels = for {_, rows} <- groups, row <- rows, do: row.label
    frequencies = Enum.frequencies(labels)

    failed? =
      assigns[:more_failed] == true or
        Enum.any?(results, fn {_task, result} -> result == :error end)

    assigns =
      assign(assigns,
        places: places,
        groups: groups,
        frequencies: frequencies,
        requests: requests(assigns),
        here: here(assigns),
        actions: actions(),
        named:
          case results do
            %{names: :error} -> "failed"
            %{names: _} -> "true"
            _ -> nil
          end,
        missing:
          for({_task, {_found, errors}} <- results, board <- errors, do: board)
          |> Enum.uniq_by(& &1.slug)
          |> missing(failed?),
        empty?:
          assigns.query != nil and assigns.pending == [] and groups == [] and not failed? and
            not Enum.any?(
              places ++ here(assigns) ++ actions(),
              &label_hit?(&1, assigns.query)
            ),
        searching: searching(assigns.pending),
        searched_note: if(lines != [], do: Enum.join(lines, " ")),
        narrow?: narrow?,
        more_elsewhere: if(narrow?, do: more_elsewhere(assigns.scope, assigns.hidden)),
        all_read?: Enum.all?(notes, &elem(&1, 1)),
        terminals: assigns[:notes][:terminals]
      )

    ~H"""
    <div
      id={@id}
      class="contents"
      data-query={@query || ""}
      data-named={@named}
      data-said={@query && (:transcripts not in @pending or is_map_key(@results, :transcripts))}
      phx-hook=".Palette"
    >
      <.form
        for={to_form(%{}, as: nil)}
        id="palette-form"
        phx-change="palette-search"
        class="flex items-center gap-2 px-4 py-3"
      >
        <.input
          id="palette-query"
          bare
          role="combobox"
          aria-expanded="true"
          aria-autocomplete="list"
          aria-controls="palette-options"
          name="q"
          value={@query || ""}
          type="search"
          aria-label="Search"
          autocomplete="off"
          autocorrect="off"
          autocapitalize="off"
          spellcheck="false"
          placeholder="Search Ontic"
          phx-debounce="40"
          class="min-w-0 flex-1 min-h-(--o-hit) rounded-lg border border-edge bg-canvas px-3 text-body text-ink"
        />
        <.button
          id="palette-cancel"
          type="button"
          intent={:tertiary}
          phx-click={close_sheet("palette")}
        >
          Cancel
        </.button>
      </.form>
      <div
        :if={@scope != :all}
        id="palette-scope"
        data-focus={DomainFocus.value(@scope)}
        data-wide={@wide?}
        class="flex shrink-0 items-center justify-between gap-3 px-4 pb-2 text-meta text-graphite"
      >
        <p :if={@narrow?} class="flex min-w-0 items-center gap-1">
          <.scope_tag scope={@scope} /> only
        </p>
        <p :if={@wide?} class="min-w-0">{DomainFocus.label(:all)}</p>
        <span role="status" class="sr-only">{@more_elsewhere}</span>
        <.button
          id="palette-scope-switch"
          type="button"
          size="xs"
          class="shrink-0"
          phx-click={
            JS.push("palette-scope", value: %{all: @narrow?}) |> JS.focus(to: "#palette-query")
          }
        >
          {cond do
            @wide? -> "Show #{DomainFocus.label(@scope)} only"
            @more_elsewhere -> @more_elsewhere
            true -> "Search all"
          end}
        </.button>
      </div>
      <div
        id="palette-results"
        class="flex min-h-0 flex-col overflow-auto overscroll-contain px-4 pb-4 *:shrink-0"
      >
        <p
          :if={@empty?}
          id="palette-no-results"
          role="status"
          class="px-2 py-3 text-body-sm text-graphite"
        >
          {cond do
            not @all_read? -> "Nothing found so far. Not every conversation was read."
            @narrow? -> "No matches in #{DomainFocus.label(@scope)}."
            true -> "No matches. Try another search."
          end}
        </p>
        <.row_menus
          id="palette-options"
          rows="[data-palette-row]"
          role="listbox"
          aria-label="Search results"
        >
          <%!-- What waits on them comes first, before an exact name too. --%>
          <section
            :if={@requests != []}
            id="palette-waiting"
            role="group"
            aria-labelledby="palette-group-waiting"
            class="order-first mb-3 shrink-0"
            hidden
          >
            <h3 id="palette-group-waiting" class="px-2 py-1 text-meta font-semibold text-graphite">
              Waiting on you
            </h3>
            <.palette_row
              :for={{row, index} <- Enum.with_index(@requests)}
              id={palette_id("Waiting", row, index)}
              row={row}
            />
          </section>
          <section
            :if={@here != []}
            id="palette-here"
            role="group"
            aria-labelledby="palette-group-here"
            class="mb-3 shrink-0 data-first:order-first"
          >
            <h3 id="palette-group-here" class="px-2 py-1 text-meta font-semibold text-graphite">
              On this page
            </h3>
            <.palette_row
              :for={{row, index} <- Enum.with_index(@here)}
              id={palette_id("Here", row, index)}
              row={row}
            />
          </section>
          <%!-- Places never come from the server after the first paint:
               the .Palette hook filters them as they type, so no patch
               fights the filter. --%>
          <section
            id="palette-places"
            phx-update="ignore"
            role="group"
            aria-labelledby="palette-group-places"
            class="mb-3 last:mb-0"
          >
            <h3 id="palette-group-places" class="px-2 py-1 text-meta font-semibold text-graphite">
              Places
            </h3>
            <.palette_row
              :for={{row, index} <- Enum.with_index(@places)}
              id={palette_id("Places", row, index)}
              row={row}
            />
          </section>
          <%!-- The hook puts it on the place Terminals, which no patch reaches. --%>
          <span :if={@terminals} id="palette-terminals-count" hidden>
            <.terminal_count open={elem(@terminals, 0)} waits={elem(@terminals, 1)} />
          </span>
          <section
            id="palette-local-threads"
            phx-update="ignore"
            role="group"
            aria-label="Threads"
            class="mb-3 last:mb-0"
            hidden
          >
          </section>
          <section
            :for={{{group, rows}, group_index} <- Enum.with_index(@groups)}
            id={"palette-group-" <> group_key(group)}
            role="group"
            aria-labelledby={"palette-group-#{group_index}"}
            class="mb-3 last:mb-0"
          >
            <h3
              id={"palette-group-#{group_index}"}
              class="px-2 py-1 text-meta font-semibold text-graphite"
            >
              {group}
            </h3>
            <.palette_row
              :for={{row, index} <- Enum.with_index(rows)}
              id={palette_id(group, row, index)}
              context={
                if @frequencies[row.label] > 1, do: row[:what] || String.trim_trailing(group, "s")
              }
              row={row}
              target={assigns[:myself]}
            />
          </section>
          <section
            id="palette-actions"
            role="group"
            aria-labelledby="palette-group-actions"
            class="order-last mb-3 shrink-0 data-first:order-first"
          >
            <h3 id="palette-group-actions" class="px-2 py-1 text-meta font-semibold text-graphite">
              Actions
            </h3>
            <.palette_row
              :for={{row, index} <- Enum.with_index(@actions)}
              id={palette_id("Actions", row, index)}
              row={row}
            />
          </section>
        </.row_menus>
        <p
          :if={@searching}
          id="palette-searching"
          role="status"
          class="flex items-center gap-2 px-2 py-2 text-meta text-graphite"
        >
          <.spinner size="sm" /> {@searching}
        </p>
        <p
          :if={@searched_note}
          id="palette-searched"
          class="px-2 py-1 text-meta text-graphite"
        >
          {@searched_note}
        </p>
        <OnticWeb.ShellComponents.not_listed
          :if={@query not in [nil, ""] and !@searching}
          id="palette-no-catalog"
          what="Skills and MCP servers"
          machines={without_catalog()}
          class="px-2 py-1"
        />
        <div
          :if={@missing}
          id="palette-missing"
          role="status"
          class="flex flex-wrap items-center gap-x-2 px-2 text-meta text-graphite"
        >
          <span class="min-w-0 flex-1">{@missing.text}</span>
          <.button
            id="palette-retry"
            type="button"
            size="sm"
            intent={:tertiary}
            phx-click={JS.push("palette-search", value: %{q: @query})}
          >
            Retry
          </.button>
          <.diagnose id="palette-diagnose" failure={@missing.failure} />
        </div>
      </div>
      <aside
        id="palette-preview"
        phx-update="ignore"
        aria-label="Preview"
        class="overflow-y-auto overscroll-contain border-l border-line px-4 pt-4"
        hidden
      >
      </aside>
      <.portal :if={@ctx} id="palette-ctx-portal" target="#palette-context-layer">
        <.row_context
          id="palette-ctx"
          ctx={@ctx}
          layer={:top}
          close={JS.push("ctx_close", target: @myself)}
        />
      </.portal>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Palette">
        // Places, matching actions and the rail's threads answer here on
        // frame 0. A row once marked for what they typed stays marked, known by
        // what it opens and not by its place, while results land around it, so
        // Enter runs the row they saw.
        import {holder} from "@/js/search_words.js"
        const shown = el => el.getClientRects().length > 0
        const railRowSelector = "[data-thread-row], a[id^='thread-row-'], a[id^='peer-thread-']"
        const LOCAL = "#palette-waiting, #palette-here, #palette-places, #palette-local-threads, #palette-actions"
        // They stand below the messages, so none is marked before those of this machine have landed.
        const LATE = "#palette-group-sessions, #palette-group-finished-workers, #palette-group-on-other-machines"
        // A tap is shorter than this, and its click follows the finger within CLICK_MS.
        const TAP_MS = 400
        const CLICK_MS = 60
        const LATE_MS = 500
        const keyOf = row => row && (row.dataset.key || row.id)
        const words = el => (el.dataset.label || "").toLowerCase()

        export default {
          mounted() {
            this.query = this.el.querySelector("#palette-query")
            this.typed = () => { this.filter(); this.select() }
            this.focused = () => this.select()
            this.query.addEventListener("input", this.typed)
            this.query.addEventListener("focus", this.focused)
            this.el.paletteRows = () => this.rows()
            this.el.palettePreview = () => this.preview()
            this.activate = event => {
              const row = event.target.closest("[data-palette-row]")
              if (row) this.pressed = null
              if (this.unfold(row, event)) return
              const localBtn = event.target.closest("[data-rail-target]")
              if (localBtn) {
                event.preventDefault()
                const palette = document.getElementById("palette")
                if (palette) this.js().setAttribute(palette, "data-state", "closed")
                document.getElementById(localBtn.dataset.railTarget)?.click()
                return
              }
              const action = event.target.closest("[data-expand]")
              if (action) this.mark(action)
            }
            this.el.addEventListener("click", this.activate, true)
            // Results that land move the rows or draw them anew, and the browser drops the click of a
            // press on such a row. The press counts when it ends on the row it began on, whichever
            // element that is by then. A finger that scrolls or stays long is no press.
            this.press = event => {
              const held = event.metaKey || event.ctrlKey || event.shiftKey || event.altKey
              this.pressed = event.button === 0 && event.isPrimary && !held &&
                keyOf(event.target.closest("[data-palette-row]"))
              this.pressedAt = event.timeStamp
              // A finger's events can stay with the element it came down on, also once that is gone.
              if (this.pressed && event.pointerType === "touch") event.target.addEventListener("pointerup", this.release, {once: true})
            }
            this.release = event => {
              const key = this.pressed, finger = event.pointerType === "touch"
              const button = document.elementFromPoint(event.clientX, event.clientY)?.closest("button, a")
              if (!key || !button || keyOf(button.closest("[data-palette-row]")) !== key) return
              if (finger && event.timeStamp - this.pressedAt > TAP_MS) return
              // The browser's own click comes first, and clears it.
              setTimeout(() => {
                if (this.pressed !== key) return
                this.pressed = null
                const row = [...this.el.querySelectorAll("[data-palette-row]")].find(row => shown(row) && keyOf(row) === key)
                this.late = true
                row?.querySelector("button, a")?.click()
                this.late = false
                if (finger) this.dropLate(event)
              }, finger ? CLICK_MS : 0)
            }
            // On a busy page the browser's click of a finger can come after that, when Search is gone,
            // and must not press what lies below.
            this.dropLate = ({clientX, clientY}) => {
              const drop = click => {
                if (!click.isTrusted || Math.hypot(click.clientX - clientX, click.clientY - clientY) > 10) return
                click.preventDefault()
                click.stopImmediatePropagation()
                window.removeEventListener("click", drop, true)
              }
              window.addEventListener("click", drop, true)
              setTimeout(() => window.removeEventListener("click", drop, true), LATE_MS)
            }
            this.cancel = () => { this.pressed = null }
            this.el.onpointerdown = this.press
            this.el.onpointerup = this.release
            this.el.onpointercancel = this.cancel
            // Search all lasts for one opening. The next one starts with the sidebar's focus.
            const sheet = document.getElementById("palette")
            this.closing = new MutationObserver(() => {
              if (sheet.dataset.state !== "open" && this.el.querySelector("#palette-scope[data-wide]"))
                this.pushEvent("palette-scope", {all: false})
            })
            if (sheet) this.closing.observe(sheet, {attributeFilter: ["data-state"]})
            this.filter()
          },
          beforeUpdate() {
            const marked = this.marked()
            if (marked) this.key = keyOf(marked)
            const group = marked?.matches("[data-expand]") && marked.closest("section")
            this.expansion = group && {
              group: group.id,
              seen: new Set([...group.querySelectorAll("[data-palette-row]:not([data-expand])")]
                .filter(shown).map(keyOf))
            }
          },
          updated() {
            this.filter()
            this.select(this.expansion)
          },
          destroyed() {
            this.closing.disconnect()
            this.el.removeEventListener("click", this.activate, true)
            this.el.onpointerdown = this.el.onpointerup = this.el.onpointercancel = null
            this.query.removeEventListener("input", this.typed)
            this.query.removeEventListener("focus", this.focused)
          },
          text() { return this.query.value.trim() },
          synced() { return this.text() === (this.el.dataset.query || "") },
          marked() { return this.el.querySelector("[data-palette-row][aria-selected=true]") },
          // The rows they can reach, top to bottom as drawn. Before the server
          // has the words they typed, only what the browser filtered itself.
          rows() {
            const synced = this.synced()
            return [...this.el.querySelectorAll("[data-palette-row]")]
              .filter(row => shown(row) && (synced || row.closest(LOCAL)))
              .map((row, at) => ({row, at, top: row.getBoundingClientRect().top}))
              .sort((a, b) => a.top - b.top || a.at - b.at)
              .map(({row}) => row)
          },
          filter() {
            const q = this.text().toLowerCase()
            const holds = holder(q)
            const places = this.el.querySelector("#palette-places")
            const actions = [...this.el.querySelectorAll("#palette-here, #palette-actions")]
            const count = this.el.querySelector("#palette-terminals-count")
            const counted = places?.querySelector("[data-terminals]")
            if (count && counted) counted.innerHTML = count.innerHTML
            // What waits shows only for its verb or for words of what it asks.
            const verb = row => q !== "" && (row.dataset.verbs || "").split(" ").some(verb => verb && verb.startsWith(q))
            const asked = row => q !== "" && (verb(row) || holds(row.dataset.request) > 0)
            const keep = (section, hit) => {
              let any = false
              for (const row of section?.querySelectorAll("[data-palette-row]") || []) {
                row.hidden = "request" in row.dataset ? !asked(row) : q !== "" && !hit(words(row)) && !verb(row)
                any = any || !row.hidden
              }
              if (section) section.hidden = !any
              return any
            }
            keep(this.el.querySelector("#palette-waiting"))
            keep(places, holds)
            for (const section of actions) keep(section, holds)
            const none = this.el.querySelector("#palette-no-results")
            if (none) none.hidden = !!this.el.querySelector("[data-request]:not([hidden])")
            this.filterRailThreads(q, holds)
            // An action they named leads, unless something is called just that.
            const named = q !== "" && [...this.el.querySelectorAll("[data-palette-row]")]
              .some(row => words(row) === q && !actions.some(section => section.contains(row)) && (this.synced() || row.closest(LOCAL)))
            for (const section of actions) section.toggleAttribute("data-first", q !== "" && !named)
          },
          filterRailThreads(q, holds) {
            const section = this.el.querySelector("#palette-local-threads")
            if (!section) return
            if (!q || (this.synced() && this.el.dataset.named === "true")) {
              section.textContent = ""
              section.hidden = true
              return
            }
            const seen = new Set()
            const matches = []
            for (const row of document.querySelectorAll("#rail-scroll " + railRowSelector.split(",").join(", #rail-scroll "))) {
              if (!row.id || seen.has(row.id)) continue
              const nameEl = row.querySelector("[data-name]")
              const label = (nameEl ? nameEl.textContent : row.textContent || "").replace(/\s+/g, " ").trim()
              const lower = label.toLowerCase()
              const held = holds(label)
              if (!held) continue
              seen.add(row.id)
              const href = row.getAttribute("href") || row.querySelector("a[href]")?.getAttribute("href")
              const machine = row.id.startsWith("peer-thread-") ? row.id.slice(12).split("--")[0] : ""
              matches.push({id: row.id, label, href, machine, rank: lower === q ? 0 : (2 - held) * 2 + (lower.startsWith(q) ? 1 : 2)})
            }
            // The rail lists what was used last first, so equals keep its order.
            matches.sort((a, b) => a.rank - b.rank)
            const top = matches.slice(0, 8)
            section.textContent = ""
            if (top.length === 0) {
              section.hidden = true
              return
            }
            const heading = document.createElement("h3")
            heading.id = "palette-group-local-threads"
            heading.className = "px-2 py-1 text-meta font-semibold text-graphite"
            heading.textContent = "Threads"
            section.append(heading)
            top.forEach((match, index) => {
              const row = document.createElement("div")
              row.id = "palette-local-thread-" + index
              row.dataset.paletteRow = ""
              row.dataset.localMatch = "true"
              row.dataset.label = match.label
              if (match.href) row.dataset.key = match.href
              row.setAttribute("role", "option")
              row.setAttribute("aria-selected", "false")
              row.className = "relative current:before:absolute current:before:inset-y-1 current:before:left-0 current:before:w-0.5 current:before:rounded-full current:before:bg-ink group"
              const btn = document.createElement("button")
              btn.type = "button"
              btn.tabIndex = -1
              btn.dataset.railTarget = match.id
              btn.className = "menu-item"
              const labelSpan = document.createElement("span")
              labelSpan.className = "min-w-0 flex-1 truncate"
              labelSpan.textContent = match.label
              btn.append(labelSpan)
              if (match.machine) {
                const machine = document.createElement("span")
                machine.className = "shrink-0 text-meta text-graphite"
                machine.textContent = match.machine
                btn.append(machine)
              }
              row.append(btn)
              section.append(row)
            })
            section.hidden = false
          },
          select(expansion) {
            const text = this.text()
            if (text !== this.last) this.key = this.unfolded = null
            this.last = text
            const rows = this.rows()
            let pick = this.key && rows.find(row => keyOf(row) === this.key)
            if (expansion) {
              const results = rows.filter(row => !row.hasAttribute("data-expand") &&
                row.closest("section")?.id === expansion.group)
              // An intermediate patch may still show the action while the page loads.
              pick = results.find(row => !expansion.seen.has(keyOf(row))) || pick || results.at(-1)
            }
            // Nothing is marked for them on a fact or a session while the names
            // still load. A row that waits on them may be marked, since choosing it
            // only opens its card.
            const waiting = text !== "" && this.synced() && this.el.hasAttribute("data-query") &&
              this.el.querySelector("#palette-searching") && !this.el.dataset.named
            const said = "said" in this.el.dataset
            this.mark(pick || rows.find(row => (!waiting || row.closest(LOCAL)) && (said || !row.closest(LATE))))
          },
          mark(pick) {
            this.key = keyOf(pick) || null
            for (const row of this.el.querySelectorAll("[data-palette-row]")) {
              row.setAttribute("aria-selected", String(row === pick))
            }
            if (pick) this.query.setAttribute("aria-activedescendant", pick.id)
            else this.query.removeAttribute("aria-activedescendant")
            this.preview()
          },
          // On the desk the marked row's preview stands beside the list. In a narrow window the first
          // tap opens it under its row, the next one closes it, and its button goes there. Enter
          // on an open one goes there too.
          narrow() { return !matchMedia("(width >= 60rem)").matches },
          unfold(row, event) {
            const own = row?.querySelector(":scope > [data-preview]")
            if (!own || own.contains(event.target) || !this.narrow()) return false
            const open = this.unfolded === keyOf(row)
            if (open && event.detail === 0 && !this.late) return false
            event.preventDefault()
            event.stopImmediatePropagation()
            this.unfolded = open ? null : keyOf(row)
            this.mark(row)
            row.scrollIntoView({block: "nearest"})
            return true
          },
          preview() {
            const narrow = this.narrow()
            for (const row of this.el.querySelectorAll("[data-palette-row]:has(> [data-preview])"))
              row.toggleAttribute("data-unfolded", narrow && keyOf(row) === this.unfolded)
            const beside = this.el.querySelector("#palette-preview")
            const from = !narrow && this.marked()?.querySelector(":scope > [data-preview]")
            beside.hidden = !from
            if (!from || this.beside === from.innerHTML) return
            this.beside = beside.innerHTML = from.innerHTML
            beside.scrollTop = 0
          }
        }
      </script>
    </div>
    """
  end

  attr :open, :integer, required: true
  attr :waits, :integer, required: true

  defp terminal_count(assigns) do
    ~H"""
    {@open} open<span :if={@waits > 0}> · <b class="font-semibold text-turn-ink">{@waits} {if @waits == 1,
      do: "needs",
      else: "need"} you</b></span>
    """
  end

  attr :scope, :any, required: true

  defp scope_tag(%{scope: {:space, slug}} = assigns) do
    assigns = assign(assigns, :space, Ontic.Spaces.by_slug(slug))
    ~H"<.space_tag :if={@space} space={@space} />"
  end

  defp scope_tag(assigns), do: ~H"<.domain_tag domain={@scope} />"

  # "2 more in Personal", with a plus where a search stopped at its limit.
  defp more_elsewhere(scope, hidden) do
    count =
      hidden
      |> Map.values()
      |> Enum.reduce(MapSet.new(), &MapSet.union(&1.ids, &2))
      |> MapSet.size()

    plus = if Enum.any?(hidden, fn {_task, %{full: full}} -> full != [] end), do: "+"
    if count > 0, do: "#{count}#{plus} more #{elsewhere(scope)}"
  end

  defp elsewhere({:space, _slug} = scope), do: "outside #{DomainFocus.label(scope)}"
  defp elsewhere(scope), do: "in #{scope |> DomainFocus.other() |> DomainFocus.label()}"

  defp elsewhere?({:space, _slug}), do: true
  defp elsewhere?(scope), do: DomainFocus.other(scope) in Ontic.Instances.local_domains()

  # What this search could not read, in one line. A board named by an id only
  # is counted, never shown.
  defp missing([], false), do: nil

  defp missing([], true) do
    text = "Part of the search failed, so results may be missing."
    %{text: text, failure: %{what: "Search", error: text}}
  end

  defp missing(boards, _failed?) do
    {named, unnamed} = Enum.split_with(boards, &(&1.name =~ ~r/[g-z]/i))
    shown = named |> Enum.take(2) |> Enum.map(& &1.name)
    more = length(named) - length(shown) + length(unnamed)

    what =
      case {shown, more} do
        {[], 1} -> "one board"
        {[], n} -> "#{n} boards"
        {names, 0} -> Enum.join(names, " and ")
        {names, n} -> "#{Enum.join(names, ", ")} and #{n} more"
      end

    text = "Tickets from #{what} could not be read."

    %{text: text, failure: %{what: "Ticket search", error: text, modules: ["Ontic.Bw"]}}
  end

  defp searching([]), do: nil

  defp searching(pending),
    do:
      if(:transcripts in pending or :linked in pending,
        do: "Searching messages",
        else: "Searching"
      )

  # The .Palette hook's filter, so No matches waits for a place or an
  # action too.
  defp label_hit?(row, query),
    do: Enum.any?([row.label, row[:verbs]], &(&1 && Words.match(&1, query)))

  defp group_key(group), do: group |> String.downcase() |> String.replace(" ", "-")

  # A capped group shows its first rows and a Show all row, until opened.
  defp capped(label, rows, expanded) do
    more? = List.last(rows)[:action] == "more"
    count = if more?, do: length(rows) - 1, else: length(rows)

    case @capped[label] do
      cap when is_integer(cap) and count > cap ->
        if MapSet.member?(expanded, label),
          do: rows,
          else:
            Enum.take(rows, cap) ++
              [
                %{
                  label:
                    if(more?,
                      do: "Show more sessions",
                      else: "Show all #{length(rows)} #{String.downcase(label)}"
                    ),
                  icon: "hero-chevron-down-mini",
                  action: "show_all",
                  group: label
                }
              ]

      _uncapped ->
        rows
    end
  end

  defp palette_id(group, %{action: "more"}, _index), do: "palette-more-" <> group_key(group)

  defp palette_id(group, %{action: "show_all"}, _index),
    do: "palette-show-all-" <> group_key(group)

  defp palette_id("Waiting", %{request_id: id}, _index), do: "palette-review-" <> id

  # Each remote kind pages independently, so new threads can move existing projects.
  defp palette_id(group, %{remote_id: id}, _index),
    do: "palette-" <> group_key(group) <> "-" <> id

  defp palette_id(group, _row, index),
    do: "palette-" <> group_key(group) <> "-" <> Integer.to_string(index)

  defp places do
    Enum.map(Nav.places(), fn place ->
      %{
        label: place.label,
        path: place.path,
        icon: place.icon,
        tag: place[:tag],
        counted: place.key == :terminals
      }
    end)
  end

  # What they can do with the page they are on.
  defp here(assigns) do
    path = assigns[:path] || ""

    waiting(assigns[:waiting?]) ++
      thread(path) ++
      pin(assigns[:pin]) ++
      new_here(path, assigns[:new_there]) ++
      artifacts(path, assigns[:artifacts_there?]) ++
      [
        %{label: "Annotate page", icon: "hero-camera-mini", action: "snap", keys: "annotate"},
        %{
          label: "Comment on a part",
          icon: "hero-cursor-arrow-rays-mini",
          action: "snap_part"
        }
      ]
  end

  # What works anywhere.
  defp actions do
    [
      %{label: "New thread", icon: "hero-pencil-square-mini", action: "new_thread"},
      %{
        label: "Import CLI Session...",
        icon: "hero-arrow-down-tray-mini",
        action: "import_cli"
      },
      %{label: "New ticket", icon: "hero-plus-mini", path: ~p"/tickets/new"},
      %{label: "Start a worker", icon: "hero-play-mini", path: ~p"/workers?start=worker"},
      %{
        label: "Hide sidebar",
        icon: "hero-bars-3-center-left-mini",
        action: "sidebar",
        desk?: true,
        sidebar: :shown
      },
      %{
        label: "Show sidebar",
        icon: "hero-bars-3-center-left-mini",
        action: "sidebar",
        desk?: true,
        sidebar: :hidden
      },
      %{label: "Flip the theme", icon: "hero-moon", action: "theme"}
    ] ++ machines()
  end

  defp waiting(true),
    do: [%{label: "Answer what waits on you", icon: "hero-inbox-mini", action: "answer"}]

  defp waiting(_none), do: []

  defp thread("/chat/" <> _), do: in_thread()

  defp thread("/instances/" <> rest),
    do: if(rest =~ ~r{^[^/]+/chat/[^/]+$}, do: in_thread(), else: [])

  defp thread(_path), do: []

  defp in_thread do
    [
      %{
        label: "Find in this thread",
        icon: "hero-document-magnifying-glass-mini",
        action: "find"
      },
      %{label: "Jump to a message", icon: "hero-queue-list-mini", action: "jump"},
      last_sent()
    ]
  end

  # `OnticWeb.Rail` says which, from the row of the open thread or worker.
  defp pin("pin"), do: [%{label: "Pin to top", icon: Ontic.Icons.of(:pin, :mini), action: "pin"}]

  defp pin("unpin"),
    do: [%{label: "Unpin", icon: Ontic.Icons.of(:unpin, :mini), action: "pin", verbs: "pin"}]

  defp pin(_none), do: []

  defp last_sent,
    do: %{label: "Last turn", icon: "hero-arrow-up-mini", action: "last_sent"}

  # `there` is the project of the open thread of a linked machine, as `OnticWeb.Rail` says it.
  defp new_here(path, there) do
    if there || path =~ ~r{^/(chat|projects)/(?!new$)[^/]+$},
      do: [
        %{
          label: "New thread here",
          icon: "hero-pencil-square-mini",
          action: "new_here",
          there: there
        }
      ],
      else: []
  end

  # The rail's machine strip, picked by name. Only the desk shows the rail.
  defp machines do
    case Enum.reject(Retire.without(Store.list()), &(&1[:status] == :offline)) do
      [] ->
        []

      peers ->
        for name <- [Ontic.Instances.name() | Enum.map(peers, & &1.name)] do
          %{
            label: "Show only #{name}",
            icon: "hero-server-mini",
            action: "machine",
            machine: name,
            desk?: true
          }
        end
    end
  end

  # A thread, an agent and a project each keep what was made there
  # (OnticWeb.ArtifactsDrawer); no other page has the pane.
  # A linked thread has the pane where its machine sends artifacts, which its page says.
  defp artifacts(path, there?) do
    if there? || path =~ ~r{^/(chat|agents|projects)/(?!new$)[^/]+$},
      do: [%{label: "Open Artifacts", icon: "hero-window-mini", action: "artifacts"}],
      else: []
  end

  defp requests(assigns), do: Enum.map(assigns[:requests] || [], &request/1)

  # `asks` holds the words that find it. An agent's name is not among them, so
  # looking for an agent lists no request.
  defp request(%{group: group} = row) when group in @requests do
    target = request_target(row.data)
    name = row.who[:name]

    Map.merge(waiting_row(row), %{
      label: if(name && target, do: "Review request from #{name}", else: "Review #{row.title}"),
      detail: target,
      asks: Enum.join([row.title, target, row.data[:instance]], " "),
      verbs: "approve review"
    })
  end

  defp request(row), do: waiting_row(row)

  defp waiting_row(row) do
    %{
      label: row.title,
      detail: row.who[:name],
      asks: Enum.join([row.title, row.data[:instance]], " "),
      icon: "hero-eye",
      action: "review",
      request_id: row.id,
      instance: row.data[:instance],
      mark: row.who[:pick]
    }
  end

  defp request_target(%{hold: %{target: "" <> target}}), do: target
  defp request_target(%{hold: %{payload: %{"command" => "" <> command}}}), do: command
  defp request_target(%{card: %{"target" => "" <> target}}), do: target
  defp request_target(_data), do: nil

  attr :id, :string, required: true
  attr :row, :map, required: true
  attr :context, :string, default: nil
  attr :target, :any, default: nil, doc: "the palette, which a Show all row opens its group in"

  defp palette_row(assigns) do
    # A row whose thread this machine cannot read opens nothing.
    opens? = not match?(%{preview: %{open: nil}}, assigns.row)

    assigns =
      assign(assigns,
        opens?: opens?,
        path: if(opens?, do: assigns.row[:path]),
        command: if(opens?, do: palette_command(assigns.row, assigns.target))
      )

    ~H"""
    <div
      id={@id}
      data-palette-row
      data-expand={@row[:action] in ["more", "show_all"]}
      data-label={@row.label}
      data-request={@row[:asks]}
      data-verbs={@row[:verbs]}
      data-key={
        @row[:path] ||
          "#{@row[:action]} #{@row[:group] || @row[:machine] || @row[:request_id] || @row[:sidebar]}"
      }
      role="option"
      aria-selected="false"
      hidden={@row[:request_id] != nil}
      class={
        [
          current_bar(:row),
          "group",
          @row[:desk?] && "max-desk:hidden",
          # The browser alone knows whether the sidebar is away.
          @row[:sidebar] && "phone-side:hidden",
          @row[:sidebar] == :shown && "in-data-[sidebar=hidden]:hidden",
          @row[:sidebar] == :hidden && "not-in-data-[sidebar=hidden]:hidden"
        ]
      }
    >
      <.button
        navigate={@path}
        phx-click={@command}
        intent={:tertiary}
        tabindex="-1"
        class={[
          "w-full justify-start px-2 text-left",
          @row[:snippet] not in [nil, []] && "py-1.5"
        ]}
      >
        <.agent_mark :if={@row[:mark]} mark={@row.mark} size={24} />
        <Glyphs.kind_glyph :if={@row[:glyph]} kind={@row.glyph} class="size-5" />
        <.harness_mark :if={@row[:harness]} harness={@row.harness} />
        <.icon
          :if={@row[:icon] && !(@row[:request_id] && @row[:mark])}
          name={@row.icon}
          class="size-5 text-icon"
        />
        <span class="min-w-0 flex-1 truncate">
          <%= cond do %>
            <% @row[:time] -> %>
              <span class="flex items-baseline gap-2">
                <span class="min-w-0 truncate">{@row.label}</span>
                <span class="ml-auto shrink-0 text-meta text-graphite">{@row.time}</span>
              </span>
            <% @row[:marked] not in [nil, []] -> %>
              <.marked parts={@row.marked} />
            <% true -> %>
              {@row.label}
          <% end %>
          <%!-- All else a row says shares its second line. The rest is on what it opens. --%>
          <span class="flex min-w-0 items-center gap-2 text-meta text-graphite">
            <span
              :if={@context}
              data-palette-context
              class="hidden shrink-0 text-caption leading-caption font-regular pointer-coarse:block"
            >
              {@context}
            </span>
            <span :if={@row[:board]} class="truncate">{@row.board.name}</span>
            <.domain_tag
              :if={@row[:board][:domain]}
              domain={@row.board.domain}
              class="shrink-0"
            />
            <OnticWeb.ObjectComponents.ref_after :if={@row[:board]} ref={@row.ref} />
            <span :if={@row[:detail]} class="truncate">{@row.detail}</span>
            <span :if={@row[:counted]} data-terminals class="truncate"></span>
            <span :if={@row[:said_by]} class="max-w-1/3 shrink-0 truncate">{@row.said_by}:</span>
            <.marked :if={@row[:snippet] not in [nil, []]} parts={@row.snippet} />
            <OnticWeb.WorktreeComponents.badge
              :if={@row[:worktree]}
              name={@row.worktree}
              class="*:last:truncate"
            />
          </span>
        </span>
        <.domain_tag :if={@row[:domain]} domain={@row.domain} class="shrink-0" />
        <.instance_tag :if={@row[:instance]} name={@row.instance} class="shrink-0" />
        <OnticWeb.ShellComponents.lamp :if={@row[:lamp]} kind={elem(@row.lamp, 0)} variant={:text}>
          {elem(@row.lamp, 1)}
        </OnticWeb.ShellComponents.lamp>
        <span :if={@row[:tag]} class="shrink-0 text-meta text-graphite">{@row.tag}</span>
        <.shortcut_key :if={@row[:keys]} action={@row.keys} hint />
        <kbd
          :if={@opens?}
          data-palette-key
          class="hidden rounded bg-well px-1.5 text-meta text-ink-2 pointer-fine:group-current:inline"
        >
          ↵
        </kbd>
      </.button>
      <.preview :if={@row[:preview]} preview={@row.preview} path={@row.path} />
    </div>
    """
  end

  attr :preview, :map, required: true
  attr :path, :string, required: true

  # It carries no ids: the .Palette hook copies it into #palette-preview on the desk.
  defp preview(assigns) do
    assigns = assign(assigns, facts: Enum.filter(assigns.preview[:facts] || [], & &1))

    ~H"""
    <div data-preview class="hidden px-2 pt-1">
      <div class="flex min-h-full flex-col gap-3">
        <p class="flex min-w-0 flex-wrap items-center gap-x-2 text-meta text-graphite">
          <span class="font-semibold text-ink-2">Preview</span>
          <.instance_tag name={@preview.instance || Ontic.Instances.name()} />
          <span :if={@preview.project} class="min-w-0 truncate">{@preview.project}</span>
          <span :if={@preview.place} class="tabular-nums">{@preview.place}</span>
        </p>
        <p class="text-body font-semibold text-ink wrap-anywhere">{@preview.title}</p>
        <div :if={@preview[:asked]} class="grid gap-0.5 border-l border-line-strong pl-3">
          <p class="text-meta font-semibold text-graphite">You</p>
          <p class="text-body-sm whitespace-pre-line text-ink-2 wrap-anywhere">{@preview.asked}</p>
        </div>
        <div :if={@preview[:text]} class="grid gap-0.5">
          <p class="text-meta font-semibold text-graphite">{@preview.by}</p>
          <.marked
            parts={@preview.text}
            class="text-body-sm whitespace-pre-line text-ink wrap-anywhere"
          />
        </div>
        <ul :if={@facts != []} class="grid gap-1 text-body-sm text-ink-2">
          <li :for={fact <- @facts} class="wrap-anywhere">{fact}</li>
        </ul>
        <div
          data-preview-foot
          class="sticky bottom-0 mt-auto flex items-center justify-between gap-3 bg-raised py-3"
        >
          <span class="min-w-0 truncate text-meta text-graphite">
            <%= cond do %>
              <% !@preview.open -> %>
                Opens only on {@preview.instance}
              <% @preview.instance -> %>
                Linked, {@preview.instance}
              <% true -> %>
                On this machine
            <% end %>
          </span>
          <.button :if={@preview.open} navigate={@path} intent={:secondary} class="shrink-0">
            {@preview.open}
            <kbd class="hidden text-meta text-graphite pointer-fine:inline">↵</kbd>
          </.button>
        </div>
      </div>
    </div>
    """
  end

  defp palette_command(row, target) do
    case row[:action] do
      "review" ->
        close_sheet("palette")
        |> after_close("palette-review", %{row: row.request_id})

      "theme" ->
        close_sheet("palette") |> JS.dispatch("ontic:flip-theme")

      "sidebar" ->
        close_sheet("palette") |> OnticWeb.ShellComponents.toggle_sidebar()

      "snap" ->
        close_sheet("palette") |> snap_page()

      "snap_part" ->
        close_sheet("palette") |> snap_page(:part)

      "artifacts" ->
        close_sheet("palette") |> JS.push("open", target: "#artifacts-drawer")

      "new_thread" ->
        close_sheet("palette") |> JS.push(OnticWeb.Live.Shell.new_thread_event())

      "new_here" when is_map(row.there) ->
        close_sheet("palette")
        |> JS.push(OnticWeb.Live.Shell.new_thread_event(), value: row.there)

      "new_here" ->
        close_sheet("palette") |> JS.push("palette-new-here")

      "answer" ->
        close_sheet("palette")
        |> JS.push("open",
          target: "#shell-quick-act",
          value: %{rows: ["home"], from: "palette-query"}
        )

      "find" ->
        close_sheet("palette") |> JS.push("find_open")

      "jump" ->
        close_sheet("palette") |> open_sheet("turn-index")

      "last_sent" ->
        close_sheet("palette") |> JS.dispatch("ontic:last-sent", to: "body")

      "pin" ->
        close_sheet("palette") |> JS.dispatch("click", to: "#rail-pin-open")

      "machine" ->
        close_sheet("palette")
        |> JS.dispatch("click",
          to: ~s([phx-click="pick_machine"][phx-value-name="#{row.machine}"])
        )

      "import_cli" ->
        close_sheet("palette") |> JS.dispatch("ontic:import-cli-request", to: "#shell-keys")

      action when action in ["more", "show_all"] ->
        JS.push(action, value: %{group: row.group}, target: target)

      nil ->
        close_sheet("palette")
    end
  end

  # Text with the query's words canvas on ink, tight as Find in this
  # thread marks them: no padding or radius, so a mark never grows the
  # line or splits a word. No whitespace between the segments, or the
  # browser would add spaces inside words.
  attr :parts, :list, required: true
  attr :class, :any, default: "truncate"

  defp marked(assigns) do
    ~H"""
    <span class={["block min-w-0", @class]} phx-no-format><%= for {text, hit?} <- @parts do %><%= if hit? do %><mark class="bg-ink text-canvas">{text}</mark><% else %>{text}<% end %><% end %></span>
    """
  end
end
