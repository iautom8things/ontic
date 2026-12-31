defmodule OnticWeb.SessionsLive do
  @moduledoc """
  /sessions (ontic.web.threads.req.sessions_list): every session record,
  newest first by start time, as a table on a desktop-width page and as
  cards on a phone-width page. Each row is `#session-row-<id>` and opens
  the session's reader at /sessions/<id>.

  Filters for agent, harness, end reason and kind live in the URL
  (`?agent=triage-pm&harness=codex&why=crashed&kind=extractor`). Kind
  shows chat, worker and helper sessions by default, a helper by its label
  with the agent it helped and that agent's mark; extractor and eval sessions
  show only when the kind filter picks them (04d M5), and `kind=all` shows
  every kind. When the default hides every match, as for the Backfill
  extractor, the empty state counts the hidden ones and links to them. The
  page reads records only and writes nothing.

  The sessions of linked machines stand in the same list (`OnticWeb.LinkedSessions`), each with its
  machine's name, and open there. This machine's come first onto the page, each other machine's
  once it answers. A machine that cannot answer has a line that says why, and the filter Machine
  picks one.

  Under a domain focus other than All (`OnticWeb.DomainFocus`) the list
  keeps the focus's sessions, those with no stored domain and those of
  the chief of staff or Diagnose outside a project, in the same query, and a quiet line offers Show all. A session's reader opens from
  its link under any focus.
  """
  use OnticWeb, :live_view

  import Ecto.Query, only: [from: 2, dynamic: 1, dynamic: 2]
  import Ontic.Repo.Dialect, only: [boolean: 1]
  import Ontic.Compat.LegacyOwner, only: [ended_by_owner?: 1]
  import OnticWeb.SessionComponents, only: [reasons: 0, session_row: 1]

  import OnticWeb.ShellComponents,
    only: [focus_note: 1, page_head: 1, settings_page: 1]

  import OnticWeb.Components.ScheduleComponents, only: [linked_note: 1]

  alias Ontic.{Agents, ExternalSessions, Instances, Projects, Repo, Stamp, Workers}
  alias Ontic.Ontology.JSON
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Compat.LegacyOwner
  alias Ontic.ExternalSessions.Attach
  alias Ontic.Sessions.Session
  alias OnticWeb.{DomainFocus, LinkedCliSessions, LinkedSessions}

  @page_size 30
  # How often the page asks a machine again by itself for a full page.
  @asks 3

  @kinds [
    {"", "Threads"},
    {"chat", "Chat"},
    {"worker", "Workers"},
    {"helper", "Helpers"},
    {"extractor", "Extractors"},
    {"eval", "Evals"},
    {"all", "Every kind"}
  ]
  @harnesses ~w(claude codex antigravity grok)a
  @filters ~w(agent harness why kind machine)
  @hidden_kinds [:extractor, :eval]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    loaded? = connected?(socket)
    empty_filters = Map.new(@filters, &{&1, ""})

    {:ok,
     socket
     |> assign(
       agent_options: [{"Every agent", ""}],
       agent_options_loaded?: false,
       filters: empty_filters,
       form: to_form(empty_filters),
       filtered?: false,
       count: 0,
       hidden: [],
       more?: false,
       loaded?: loaded?,
       loading?: loaded?,
       notes: %{},
       asking: MapSet.new(),
       machines: [],
       any?: false,
       now: DateTime.utc_now(),
       import_sheet: nil
     )
     |> put_private(:sessions_key, nil)
     |> stream_configure(:sessions, dom_id: &("session-row-" <> &1.id))
     |> stream(:sessions, [])}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    filters =
      @filters
      |> Map.new(&{&1, Map.get(params, &1, "")})
      |> normalize_filters()

    open_import? = params["import"] in ["1", "true"]
    focus = DomainFocus.wall(socket.assigns.domain_focus)
    next_key = {filters, focus}

    socket =
      if connected?(socket) do
        socket =
          if next_key != socket.private[:sessions_key] do
            load_async(socket, filters, focus)
          else
            socket
          end

        if open_import? and is_nil(socket.assigns.import_sheet),
          do: open_import_sheet(socket),
          else: socket
      else
        assign(socket,
          filters: filters,
          form: to_form(filters),
          filtered?: Enum.any?(filters, fn {_key, value} -> value != "" end)
        )
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info({:domain_focus_changed, _focus}, socket) do
    if connected?(socket) do
      focus = DomainFocus.wall(socket.assigns.domain_focus)
      {:noreply, load_async(socket, socket.assigns.filters, focus)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # A bookmarked filter can hold the old spelling.
  defp normalize_filters(filters), do: Map.update!(filters, "why", &LegacyOwner.current/1)

  defp load_async(socket, filters, focus) do
    scoped = Map.put(filters, :focus, focus)
    need_agents? = not socket.assigns.agent_options_loaded?
    key = {filters, focus}

    # What a linked machine still answers for the filters before these is dropped by its key.
    linked = LinkedSessions.machines()
    here? = filters["machine"] in ["", Instances.name()]

    socket
    |> put_private(:sessions_key, key)
    |> put_private(:sessions_of, %{})
    |> put_private(:sessions_shown, @page_size)
    |> put_private(:sessions_asks, %{})
    |> assign(
      machines: Enum.map(linked, &elem(&1, 0)),
      notes: for({name, "" <> why} <- linked, asked?(filters, name), into: %{}, do: {name, why}),
      asking: MapSet.new(),
      filters: filters,
      form: to_form(filters),
      filtered?: Enum.any?(filters, fn {_key, value} -> value != "" end),
      loading?: true,
      loaded?: true
    )
    |> start_async(:load_sessions, fn ->
      {agent_options, {rows, cursor}} =
        Repo.read_many([
          fn ->
            if need_agents?,
              do: [{"Every agent", ""} | Enum.map(Agents.list(), &{&1.name, &1.slug})],
              else: nil
          end,
          fn -> if here?, do: page(scoped, nil), else: {[], nil} end
        ])

      hidden = if here? and rows == [], do: hidden(scoped), else: []
      any? = linked != [] or rows != [] or hidden != [] or Repo.exists?(Session)

      {key,
       %{
         agent_options: agent_options,
         rows: rows,
         cursor: cursor,
         hidden: hidden,
         any?: any?,
         now: DateTime.utc_now()
       }}
    end)
    |> then(fn socket ->
      for {name, nil} <- linked, asked?(filters, name), reduce: socket do
        socket -> ask(socket, name, nil)
      end
    end)
  end

  defp asked?(%{"machine" => picked}, name), do: picked in ["", name]

  # A page of the machine `name`, off the page's process.
  defp ask(socket, name, cursor) do
    {filters, focus} = key = socket.private.sessions_key
    scoped = Map.put(filters, :focus, focus)

    socket
    |> update(:asking, &MapSet.put(&1, name))
    |> start_async({:there, name}, fn -> {key, LinkedSessions.read(name, scoped, cursor)} end)
  end

  # Each machine's pages so far, with the cursor of its next one.
  defp came(socket, name, {rows, cursor}) do
    {was, _cursor} = Map.get(socket.private.sessions_of, name, {[], nil})
    rows = Enum.uniq_by(was ++ rows, & &1.id)

    socket
    |> put_private(:sessions_of, Map.put(socket.private.sessions_of, name, {rows, cursor}))
    |> update(:notes, &Map.delete(&1, name))
    |> again(name)
    |> show()
  end

  # A link for one domain can leave a linked machine's page short.
  defp again(socket, name) do
    %{sessions_of: %{^name => {rows, cursor}}, sessions_shown: shown, sessions_asks: asks} =
      socket.private

    if name != :here and cursor != nil and length(rows) < shown and (asks[name] || 0) < @asks do
      socket
      |> put_private(:sessions_asks, Map.update(asks, name, 1, &(&1 + 1)))
      |> ask(name, cursor)
    else
      socket
    end
  end

  # What a machine refuses leaves the page.
  defp gone(socket, name) do
    socket |> put_private(:sessions_of, Map.delete(socket.private.sessions_of, name)) |> show()
  end

  # The newest of all of them, as many as the page shows.
  defp show(socket) do
    %{sessions_of: of, sessions_shown: shown} = socket.private
    rows = Enum.flat_map(of, fn {_name, {rows, _cursor}} -> rows end)
    down_to = down_to(socket)

    list =
      rows
      |> Enum.filter(&(newest(&1) >= down_to))
      |> Enum.sort_by(&newest/1, :desc)
      |> Enum.take(shown)

    socket
    |> assign(
      count: length(list),
      more?:
        length(rows) > length(list) or
          Enum.any?(of, fn {_name, {_rows, cursor}} -> cursor != nil end)
    )
    |> stream(:sessions, list, reset: true)
  end

  # A machine that has more than it sent can have some that belong above older rows of the others.
  # So the list ends at its last row, unless a line says that it is asked or away.
  defp down_to(%{private: %{sessions_of: of, sessions_shown: shown}, assigns: assigns}) do
    for {name, {[_ | _] = rows, cursor}} <- of,
        cursor != nil and length(rows) < shown,
        name not in assigns.asking and not is_map_key(assigns.notes, name),
        reduce: {0, 0} do
      down_to -> rows |> List.last() |> newest() |> max(down_to)
    end
  end

  # By start, one with none last, as `page/2` orders them.
  defp newest(%{session: session}) do
    unix = &if(&1, do: DateTime.to_unix(&1, :microsecond), else: 0)
    {unix.(session.started_at), unix.(session.inserted_at)}
  end

  @impl Phoenix.LiveView
  def handle_async(:load_sessions, {:ok, {key, data}}, socket) do
    if socket.private[:sessions_key] == key do
      socket =
        if data.agent_options do
          assign(socket, agent_options: data.agent_options, agent_options_loaded?: true)
        else
          socket
        end

      {:noreply,
       socket
       |> assign(loading?: false, hidden: data.hidden, any?: data.any?, now: data.now)
       |> came(:here, {data.rows, data.cursor})}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:there, name}, result, socket) do
    key = socket.private[:sessions_key]

    case result do
      {:ok, {^key, answer}} ->
        socket = update(socket, :asking, &MapSet.delete(&1, name))

        case answer do
          {:ok, page} -> {:noreply, came(socket, name, page)}
          {:refused, why} -> {:noreply, socket |> gone(name) |> note(name, why)}
          {:error, why} -> {:noreply, note(socket, name, why)}
        end

      {:ok, _older_filters} ->
        {:noreply, socket}

      {:exit, _reason} ->
        socket = update(socket, :asking, &MapSet.delete(&1, name))
        {:noreply, note(socket, name, "#{name} did not answer.")}
    end
  end

  def handle_async(:load_sessions, {:exit, :shutdown}, socket), do: {:noreply, socket}
  def handle_async(:load_sessions, {:exit, {:shutdown, _reason}}, socket), do: {:noreply, socket}

  def handle_async(:load_sessions, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(loading?: false)
     |> put_flash(:error, "Could not load sessions. Try reloading.")}
  end

  def handle_async(
        :discover_cli_sessions,
        {:ok, {:ok, entries, projects}},
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    {:noreply,
     assign(socket, :import_sheet, %{
       sheet
       | loading?: false,
         entries: entries,
         projects: projects,
         error: nil
     })}
  end

  def handle_async(
        :discover_cli_sessions,
        {:ok, {:error, _reason}},
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    {:noreply,
     assign(socket, :import_sheet, %{
       sheet
       | loading?: false,
         error: "Could not scan local CLI sessions. Paste a file path or session ID instead."
     })}
  end

  def handle_async(
        :discover_cli_sessions,
        {:exit, _reason},
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    {:noreply,
     assign(socket, :import_sheet, %{
       sheet
       | loading?: false,
         error: "Could not scan local CLI sessions. Paste a file path or session ID instead."
     })}
  end

  def handle_async(:discover_cli_sessions, _result, socket), do: {:noreply, socket}

  # An answer of the linked machine that the sheet asked last.
  def handle_async(
        :cli_there,
        {:ok, {ask, result}},
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    sheet = %{sheet | asking: nil, error: nil}

    case result do
      {:ok, path} when is_binary(path) ->
        {:noreply, socket |> assign(:import_sheet, nil) |> push_navigate(to: path)}

      {:ok, found} ->
        sheet = %{sheet | projects: found.projects}

        {:noreply,
         assign(
           socket,
           :import_sheet,
           if(ask == :search,
             do: %{sheet | entries: found.entries, searched?: true},
             else: %{sheet | inspected: List.first(found.entries)}
           )
         )}

      {:closed, why} ->
        {:noreply, assign(socket, :import_sheet, %{nothing_there(sheet) | error: why})}

      {:error, why} ->
        {:noreply, assign(socket, :import_sheet, %{sheet | error: why})}
    end
  end

  def handle_async(:cli_there, {:exit, reason}, socket)
      when reason not in [:shutdown, {:shutdown, :cancel}] do
    {:noreply,
     update(
       socket,
       :import_sheet,
       &(&1 && %{&1 | asking: nil, error: "Could not read the answer. Try again."})
     )}
  end

  def handle_async(:cli_there, _result, socket), do: {:noreply, socket}

  defp note(socket, name, why), do: update(socket, :notes, &Map.put(&1, name, why))

  # The URL filters plus the domain focus, which narrows the query but is
  # no filter of the page's own.
  defp scoped(filters, socket),
    do: Map.put(filters, :focus, DomainFocus.wall(socket.assigns.domain_focus))

  @impl Phoenix.LiveView
  def handle_event("filter", params, socket) do
    query = for key <- @filters, (value = params[key]) not in [nil, ""], do: {key, value}
    {:noreply, push_patch(socket, to: ~p"/sessions?#{query}")}
  end

  def handle_event("show_sessions", _params, %{assigns: %{more?: false}} = socket),
    do: {:noreply, socket}

  def handle_event("show_sessions", _params, socket) do
    shown = socket.private.sessions_shown + @page_size

    short =
      for {name, {rows, cursor}} <- socket.private.sessions_of,
          cursor != nil and length(rows) < shown,
          do: {name, cursor}

    socket = socket |> put_private(:sessions_shown, shown) |> put_private(:sessions_asks, %{})

    {:noreply,
     short
     |> Enum.reduce(socket, fn
       {:here, cursor}, socket ->
         came(socket, :here, page(scoped(socket.assigns.filters, socket), cursor))

       {name, cursor}, socket ->
         if name in socket.assigns.asking, do: socket, else: ask(socket, name, cursor)
     end)
     |> show()}
  end

  def handle_event("open_import_sheet", _params, socket) do
    {:noreply, open_import_sheet(socket)}
  end

  def handle_event("close_import_sheet", _params, socket) do
    query =
      for key <- @filters,
          (value = socket.assigns.filters[key]) not in [nil, ""],
          do: {key, value}

    {:noreply,
     socket
     |> cancel_async(:discover_cli_sessions)
     |> cancel_async(:cli_there)
     |> assign(:import_sheet, nil)
     |> push_patch(to: ~p"/sessions?#{query}", replace: true)}
  end

  def handle_event(
        "refresh_import_cli",
        _params,
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    if sheet.machine == "" do
      {:noreply, start_discover_cli(socket, %{sheet | loading?: true, error: nil})}
    else
      focus = DomainFocus.wall(socket.assigns.domain_focus)
      search = fn -> LinkedCliSessions.ask_search(sheet.machine, focus) end
      {:noreply, ask_there(socket, sheet, :search, search)}
    end
  end

  def handle_event("refresh_import_cli", _params, socket), do: {:noreply, socket}

  def handle_event(
        "import_cli_change",
        %{"import_cli" => params},
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    updated = %{
      sheet
      | source_input: Map.get(params, "source", sheet.source_input),
        harness_hint: Map.get(params, "harness", sheet.harness_hint),
        project_id: Map.get(params, "project_id", sheet.project_id),
        mode: parse_import_mode(Map.get(params, "mode", Atom.to_string(sheet.mode))),
        q: Map.get(params, "q", sheet.q),
        error: nil
    }

    {:noreply, pick_import_machine(socket, updated, Map.get(params, "machine", sheet.machine))}
  end

  def handle_event("import_cli_change", _params, socket), do: {:noreply, socket}

  def handle_event(
        "import_cli_mode",
        %{"mode" => mode},
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    {:noreply, assign(socket, :import_sheet, %{sheet | mode: parse_import_mode(mode)})}
  end

  def handle_event("import_cli_mode", _params, socket), do: {:noreply, socket}

  def handle_event(
        "inspect_import_source",
        params,
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    raw =
      case params do
        %{"import_cli" => %{"source" => s}} -> s
        %{"source" => s} -> s
        _ -> sheet.source_input
      end

    hint =
      case params do
        %{"import_cli" => %{"harness" => h}} -> h
        _ -> sheet.harness_hint
      end

    input = String.trim(raw || "")

    if sheet.machine == "" do
      {:noreply, inspect_here(socket, sheet, input, hint)}
    else
      sheet = %{sheet | source_input: input, harness_hint: hint, inspected: nil}
      find = fn -> LinkedCliSessions.ask_find(sheet.machine, input, hint) end
      {:noreply, ask_there(socket, sheet, :find, find)}
    end
  end

  def handle_event("inspect_import_source", _params, socket), do: {:noreply, socket}

  def handle_event(
        "attach_inspected_cli",
        _params,
        %{assigns: %{import_sheet: %{inspected: %{} = entry} = sheet}} = socket
      ) do
    do_attach_cli(socket, entry, sheet)
  end

  def handle_event("attach_inspected_cli", _params, socket), do: {:noreply, socket}

  def handle_event(
        "attach_cli_session",
        %{"index" => raw_idx},
        %{assigns: %{import_sheet: %{} = sheet}} = socket
      ) do
    with {idx, ""} <- Integer.parse(to_string(raw_idx)),
         %{} = entry <- Enum.at(filtered_import_entries(sheet), idx) do
      do_attach_cli(socket, entry, sheet)
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("attach_cli_session", _params, socket), do: {:noreply, socket}

  defp open_import_sheet(socket) do
    sheet = %{
      machine: "",
      machines: LinkedCliSessions.machines(),
      note: nil,
      asking: nil,
      searched?: false,
      loading?: true,
      entries: [],
      projects: [],
      source_input: "",
      harness_hint: "",
      project_id: "",
      mode: :native,
      q: "",
      inspected: nil,
      error: nil
    }

    start_discover_cli(socket, sheet)
  end

  defp start_discover_cli(socket, sheet) do
    domain = DomainFocus.wall(socket.assigns.domain_focus)

    discover_opts =
      [limit: 30] ++ if(domain in [:work, :personal], do: [domain: domain], else: [])

    socket
    |> assign(:import_sheet, sheet)
    |> start_async(:discover_cli_sessions, fn ->
      {discovered, projects} =
        Repo.read_many([
          fn -> ExternalSessions.discover(discover_opts) end,
          fn -> Projects.list(as: :owner) end
        ])

      case discovered do
        {:ok, entries} -> {:ok, entries, projects}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp inspect_here(socket, sheet, input, hint) do
    sheet = %{sheet | source_input: input, harness_hint: hint}

    sheet =
      case ExternalSessions.inspect_source(input, inspect_opts(hint)) do
        {:ok, entry} -> %{sheet | inspected: entry, error: nil}
        {:error, reason} -> %{sheet | inspected: nil, error: import_error_message(reason)}
      end

    assign(socket, :import_sheet, sheet)
  end

  # The sheet for another machine is empty until the owner asks that machine.
  defp pick_import_machine(socket, %{machine: machine} = sheet, machine),
    do: assign(socket, :import_sheet, sheet)

  defp pick_import_machine(socket, sheet, machine) do
    socket = socket |> cancel_async(:discover_cli_sessions) |> cancel_async(:cli_there)
    sheet = nothing_there(%{sheet | asking: nil, q: ""})

    case List.keyfind(sheet.machines, machine, 0) do
      {name, why} ->
        assign(socket, :import_sheet, %{sheet | machine: name, note: why, loading?: false})

      nil ->
        start_discover_cli(socket, %{sheet | machine: "", note: nil, loading?: true})
    end
  end

  defp nothing_there(sheet),
    do: %{sheet | entries: [], projects: [], inspected: nil, project_id: "", searched?: false}

  defp ask_there(socket, sheet, ask, question) do
    socket
    |> assign(:import_sheet, %{sheet | asking: ask, error: nil})
    |> start_async(:cli_there, fn -> {ask, question.()} end)
  end

  defp do_attach_cli(socket, entry, %{machine: machine} = sheet) when machine != "" do
    attach = fn -> LinkedCliSessions.ask_attach(machine, entry, sheet.mode, sheet.project_id) end
    {:noreply, ask_there(socket, sheet, :attach, attach)}
  end

  defp do_attach_cli(socket, entry, sheet) do
    opts =
      [mode: sheet.mode] ++
        if(sheet.project_id != "", do: [project_id: sheet.project_id], else: [])

    case Attach.attach(entry, opts) do
      {:ok, thread} ->
        {:noreply,
         socket
         |> assign(:import_sheet, nil)
         |> push_navigate(to: "/chat/" <> thread.id)}

      {:error, reason} ->
        {:noreply, assign(socket, :import_sheet, %{sheet | error: import_error_message(reason)})}
    end
  end

  defp parse_import_mode("handoff"), do: :handoff
  defp parse_import_mode(_native), do: :native

  defp inspect_opts(hint) do
    case Enum.find(@harnesses, &(Atom.to_string(&1) == hint)) do
      nil -> []
      harness -> [harnesses: [harness]]
    end
  end

  defp filtered_import_entries(%{entries: entries, q: q}) do
    needle = q |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      entries
    else
      Enum.filter(entries, fn e ->
        haystack =
          [e[:first_prompt], e[:cwd], e[:session_id], e[:profile], to_string(e[:harness])]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" ")
          |> String.downcase()

        String.contains?(haystack, needle)
      end)
    end
  end

  defp import_error_message(:empty_input),
    do: "Paste a transcript file path or session ID first."

  defp import_error_message(:not_found),
    do: "No CLI session matched that path or ID on this machine."

  defp import_error_message(:forbidden_path),
    do: "That path is in a protected folder and cannot be imported."

  defp import_error_message(:unreadable),
    do: "Could not read that transcript file."

  defp import_error_message({:domain_rule, msg}) when is_binary(msg), do: msg
  defp import_error_message({:refused, msg}) when is_binary(msg), do: msg
  defp import_error_message(msg) when is_binary(msg), do: msg

  defp import_error_message(_reason),
    do: "Could not import that CLI session. Try another file or mode."

  ## Reads

  @doc "The first page of session rows matching the URL filters, newest first."
  @spec records(map()) :: [map()]
  def records(filters), do: filters |> page(nil) |> elem(0)

  @doc "A page of rows for the filters after `cursor`, and the cursor of the next one or nil."
  @spec page(map(), tuple() | nil) :: {[map()], tuple() | nil}
  def page(filters, cursor) do
    query =
      from [s, a] in filtered(filters),
        left_join: v in Version,
        on: v.id == s.agent_version_id,
        where: ^after_cursor(cursor),
        order_by: [desc_nulls_last: s.started_at, desc: s.inserted_at],
        limit: ^(@page_size + 1),
        select:
          {struct(s, [
             :id,
             :agent_id,
             :kind,
             :ticket_ref,
             :harness,
             :title,
             :model,
             :effort,
             :profile,
             :domain,
             :mode,
             :status,
             :started_at,
             :inserted_at,
             :ended_at,
             :end_reason
           ]), a, v.n,
           {boolean(coalesce(s.usage != ^%{}, false)),
            type(fragment("(?->'input')", s.usage), JSON),
            type(fragment("(?->'output')", s.usage), JSON),
            type(fragment("(?->'cache_read')", s.usage), JSON),
            type(fragment("(?->'cache_write')", s.usage), JSON)}}

    {found, extra} = query |> Repo.all() |> Enum.split(@page_size)

    next_cursor =
      case extra do
        [] ->
          nil

        [_] ->
          {last, _, _, _} = List.last(found)

          boundary_ids =
            for {s, _, _, _} <- found,
                s.started_at == last.started_at and s.inserted_at == last.inserted_at,
                do: s.id

          seen_ids =
            case cursor do
              {started, inserted, prev_ids}
              when started == last.started_at and inserted == last.inserted_at ->
                Enum.uniq(prev_ids ++ boundary_ids)

              _ ->
                boundary_ids
            end

          {last.started_at, last.inserted_at, seen_ids}
      end

    {decorate(found), next_cursor}
  end

  defp after_cursor(nil), do: dynamic(true)

  defp after_cursor({nil, inserted, seen_ids}) do
    dynamic(
      [s],
      is_nil(s.started_at) and
        (s.inserted_at < ^inserted or (s.inserted_at == ^inserted and s.id not in ^seen_ids))
    )
  end

  defp after_cursor({started, inserted, seen_ids}) do
    dynamic(
      [s],
      s.started_at < ^started or is_nil(s.started_at) or
        (s.started_at == ^started and
           (s.inserted_at < ^inserted or (s.inserted_at == ^inserted and s.id not in ^seen_ids)))
    )
  end

  defp decorate([]), do: []

  defp decorate(found) do
    ids = for {s, _a, _n, _usage} <- found, do: s.id
    helper_ids = for {s, _, _, _} <- found, s.kind == :helper, do: s.id

    worker_refs =
      for {s, _a, _n, _usage} <- found,
          s.kind == :worker and is_binary(s.ticket_ref),
          uniq: true,
          do: s.ticket_ref

    {next, parents, workers} =
      Repo.read_many([
        fn -> successors(ids) end,
        fn -> parents(helper_ids) end,
        fn -> Workers.by_ref(worker_refs) end
      ])

    picks =
      Agents.Icon.picks(
        Enum.uniq(for({_s, agent, _n, _usage} <- found, agent, do: agent) ++ Map.values(parents))
      )

    for {s, agent, n, usage} <- found do
      worker = if s.kind == :worker, do: workers[s.ticket_ref]

      %{
        id: s.id,
        session: %{s | usage: usage_fields(usage)},
        agent: agent,
        version: n,
        title: worker && worker.title,
        parent: parents[s.id],
        pick:
          cond do
            s.kind == :worker -> worker && Agents.Icon.stored(worker)
            parent = parents[s.id] -> picks[parent.id]
            true -> agent && picks[agent.id]
          end,
        next:
          earlier(next[{:resume, s.id, s.agent_id, s.kind, s.ticket_ref}], next[{:handoff, s.id}])
      }
    end
  end

  defp usage_fields({false, _, _, _, _}), do: nil

  defp usage_fields({true, input, output, cache_read, cache_write}) do
    %{
      "input" => input,
      "output" => output,
      "cache_read" => cache_read,
      "cache_write" => cache_write
    }
  end

  defp successors(ids) do
    Repo.all(
      from s in Session,
        where: (s.parent_session_id in ^ids and s.kind != :helper) or s.handoff_from_id in ^ids,
        order_by: [asc: s.inserted_at],
        select:
          struct(s, [
            :id,
            :agent_id,
            :kind,
            :ticket_ref,
            :parent_session_id,
            :handoff_from_id,
            :inserted_at
          ])
    )
    |> Enum.reduce(%{}, fn s, index ->
      index
      |> Map.put_new({:resume, s.parent_session_id, s.agent_id, s.kind, s.ticket_ref}, s)
      |> Map.put_new({:handoff, s.handoff_from_id}, s)
    end)
  end

  defp earlier(nil, handoff), do: handoff
  defp earlier(resume, nil), do: resume

  defp earlier(resume, handoff) do
    case DateTime.compare(resume.inserted_at, handoff.inserted_at) do
      :lt -> resume
      :gt -> handoff
      :eq -> if resume.id <= handoff.id, do: resume, else: handoff
    end
  end

  defp parents([]), do: %{}

  defp parents(ids) do
    Map.new(
      Repo.all(
        from h in Session,
          join: p in Session,
          on: p.id == h.parent_session_id,
          join: a in Agent,
          on: a.id == p.agent_id,
          where: h.id in ^ids,
          select: {h.id, a}
      )
    )
  end

  @doc """
  The extractor and eval sessions that match the agent, harness and end
  reason filters while Kind is at its default, which hides them: each kind
  with its count, extractor first, and [] when Kind picks a kind.
  """
  @spec hidden(map()) :: [{:extractor | :eval, pos_integer()}]
  def hidden(filters) do
    if kind_default?(filters["kind"]) do
      counts =
        Repo.all(
          from [s] in filtered(Map.put(filters, "kind", "all")),
            where: s.kind in ^@hidden_kinds,
            group_by: s.kind,
            select: {s.kind, count(s.id)}
        )

      for kind <- @hidden_kinds, n = counts[kind], do: {kind, n}
    else
      []
    end
  end

  # Sessions with their agent (binding a), narrowed by the filters and the
  # domain focus (:focus), which keeps sessions with no stored domain and
  # sessions of Ontic's own agents with no project (DomainFocus.own_agents/0).
  defp filtered(filters) do
    filters = Map.merge(Map.new(@filters, &{&1, ""}), filters)

    from s in Session,
      left_join: a in Agent,
      on: a.id == s.agent_id,
      where: ^kind(filters["kind"]),
      where: ^agent(filters["agent"]),
      where: ^harness(filters["harness"]),
      where: ^ended(filters["why"]),
      where: ^domain(filters[:focus])
  end

  defp domain(focus) when focus in [:work, :personal] do
    own = DomainFocus.own_agents()

    dynamic(
      [s, a],
      is_nil(s.domain) or s.domain == ^focus or
        (is_nil(s.project_id) and is_nil(a.project_id) and a.slug in ^own)
    )
  end

  defp domain(_all), do: dynamic(true)

  defp kind_default?(value), do: value not in ~w(chat worker helper extractor eval all)

  defp kind(""), do: dynamic([s], s.kind in [:chat, :worker, :helper])
  defp kind("all"), do: dynamic(true)

  defp kind(value) do
    case Enum.find(~w(chat worker helper extractor eval)a, &(Atom.to_string(&1) == value)) do
      nil -> dynamic([s], s.kind in [:chat, :worker, :helper])
      kind -> dynamic([s], s.kind == ^kind)
    end
  end

  defp agent(""), do: dynamic(true)
  defp agent(slug), do: dynamic([s, a], a.slug == ^slug)

  defp harness(value) do
    case Enum.find(@harnesses, &(Atom.to_string(&1) == value)) do
      nil -> dynamic(true)
      harness -> dynamic([s], s.harness == ^harness)
    end
  end

  defp ended("live"), do: dynamic([s], s.status != :ended)

  defp ended("ended_by_owner"),
    do: dynamic([s], s.status == :ended and ended_by_owner?(s.end_reason))

  defp ended(value) do
    case Enum.find(reasons(), fn {reason, _label} -> Atom.to_string(reason) == value end) do
      nil -> dynamic(true)
      {reason, _label} -> dynamic([s], s.status == :ended and s.end_reason == ^reason)
    end
  end

  ## Page

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="sessions-page" active={@nav_active}>
        <div id="sessions-import-listener" phx-hook=".ImportCliListener" class="hidden"></div>
        <.page_head crumbs={@crumbs} show_current_crumb={false}>
          <:actions>
            <.button
              id="sessions-import-cli"
              intent={:primary}
              size="sm"
              phx-click="open_import_sheet"
            >
              <.icon name="hero-arrow-down-tray-mini" class="size-4" /> Import CLI session…
            </.button>
          </:actions>
        </.page_head>
        <.focus_note id="sessions-focus" focus={@domain_focus} class="mb-3" />

        <.filter_bar
          :if={@loaded? and not @loading?}
          id="sessions-filters"
          form={@form}
          source={@any?}
          clear={JS.patch(~p"/sessions")}
          phx-change="filter"
        >
          <:filter
            field={:agent}
            label="Agent"
            options={@agent_options}
          />
          <:filter
            :let={option}
            field={:harness}
            label="Harness"
            options={[
              %{label: "Every harness", value: "", harness: nil}
              | for(h <- harnesses(), do: %{label: harness_text(h), value: h, harness: h})
            ]}
          >
            <.harness_name :if={option.harness} harness={option.harness} />
            <span :if={!option.harness}>{option.label}</span>
          </:filter>
          <:filter
            field={:why}
            label="Why it ended"
            options={[
              {"Any reason", ""},
              {"Still live", "live"} | for({r, label} <- reasons(), do: {label, r})
            ]}
          />
          <:filter
            :if={@machines != []}
            field={:machine}
            label="Machine"
            options={[
              {"Every machine", ""} | for(name <- [Instances.name() | @machines], do: {name, name})
            ]}
          />
          <:filter
            field={:kind}
            label="Kind"
            options={for {value, label} <- kinds(), do: {label, value}}
            show_default
          />
        </.filter_bar>

        <.linked_note
          :for={{name, why} <- @notes}
          name={name}
          id={"sessions-linked-" <> name}
          text={why}
        />
        <p
          :if={not @loading? and MapSet.size(@asking) > 0}
          id="sessions-asking"
          class="flex items-center gap-2 px-1 pb-3 text-meta text-graphite"
        >
          <.spinner size="sm" /> Asking {@asking |> Enum.sort() |> Enum.join(" and ")}
        </p>

        <div
          :if={@loaded? and @loading?}
          id="sessions-loading"
          class="flex items-center gap-2 py-8 text-body-sm text-graphite"
        >
          <.spinner size="sm" /> Loading
        </div>

        <.empty_state
          :if={@loaded? and not @loading? and not @any?}
          id="sessions-empty"
          icon={Ontic.Icons.of(:time, :outline)}
        >
          No sessions yet. Each session an agent runs leaves a record here.
        </.empty_state>

        <.empty_state
          :if={not @loading? and @any? and @count == 0 and MapSet.size(@asking) == 0}
          id="sessions-none"
          icon="hero-funnel"
        >
          {if @filtered?,
            do: "No sessions match these filters.",
            else: "No chat, worker or helper sessions yet."}
          <span class="block">
            <%= cond do %>
              <% @hidden != [] -> %>
                <span id="sessions-hidden">{hidden_line(@hidden, @filtered?)}</span>
                <.link
                  patch={show_hidden(@filters, @hidden)}
                  id="sessions-show-hidden"
                  class="font-semibold text-ink underline"
                >
                  {if total(@hidden) == 1, do: "Show it", else: "Show them"}
                </.link>
              <% @filtered? -> %>
                <.link
                  patch={~p"/sessions"}
                  id="sessions-clear"
                  class="font-semibold text-ink underline"
                >
                  Clear the filters
                </.link>
                to see every chat, worker and helper session.
              <% true -> %>
                Pick a kind to see extractor and eval sessions.
            <% end %>
          </span>
        </.empty_state>

        <div
          :if={not @loading? and @count > 0}
          class="desk:overflow-hidden desk:rounded-xl desk:border desk:border-line desk:bg-raised desk:shadow-hairline"
        >
          <div
            aria-hidden="true"
            class="hidden border-b border-line px-4 py-2.5 text-meta font-semibold text-graphite desk:grid desk:grid-cols-12 desk:gap-4"
          >
            <span class="col-span-3">Agent</span>
            <span class="col-span-3">Runs on</span>
            <span class="col-span-2">When</span>
            <span class="col-span-2">Why it ended</span>
            <span class="col-span-2 pr-7 text-right">Usage</span>
          </div>
          <%!-- Session history rows link straight to the session reader. --%>
          <div
            id="sessions"
            phx-update="stream"
            data-no-menu
            class="grid grid-cols-1 gap-2.5 desk:gap-0"
          >
            <.session_row :for={{id, row} <- @streams.sessions} id={id} row={row} now={@now} />
          </div>
        </div>

        <.button
          :if={not @loading? and @more?}
          id="sessions-more"
          intent={:secondary}
          phx-click="show_sessions"
          class="mt-3 w-full desk:w-auto"
        >
          Show 30 more
        </.button>
      </.settings_page>

      <.import_cli_sheet :if={@import_sheet} sheet={@import_sheet} />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ImportCliListener">
        export default {
          mounted() {
            this.onOpen = event => {
              event.preventDefault()
              this.pushEvent("open_import_sheet", {})
            }
            window.addEventListener("ontic:open-import-cli", this.onOpen)
          },
          destroyed() {
            window.removeEventListener("ontic:open-import-cli", this.onOpen)
          }
        }
      </script>
    </Layouts.app>
    """
  end

  attr :sheet, :map, required: true

  defp import_cli_sheet(assigns) do
    entries = filtered_import_entries(assigns.sheet)

    machine = assigns.sheet.machine
    names = Enum.map(assigns.sheet.machines, &elem(&1, 0))

    project_options =
      [{"No project", ""}] ++
        Enum.map(assigns.sheet.projects, &{&1.name, &1.id})

    harness_options = [
      {"Auto-detect", ""},
      {"Claude", "claude"},
      {"Codex", "codex"},
      {"Antigravity", "antigravity"},
      {"Grok", "grok"}
    ]

    form =
      to_form(
        %{
          "machine" => machine,
          "source" => assigns.sheet.source_input,
          "harness" => assigns.sheet.harness_hint,
          "project_id" => assigns.sheet.project_id,
          "mode" => Atom.to_string(assigns.sheet.mode),
          "q" => assigns.sheet.q
        },
        as: :import_cli
      )

    assigns =
      assign(assigns,
        entries: entries,
        there: if(machine != "", do: machine),
        machine_options: if(names != [], do: [{"This machine", ""} | Enum.map(names, &{&1, &1})]),
        busy?: assigns.sheet.asking != nil or assigns.sheet.note != nil,
        project_options: project_options,
        harness_options: harness_options,
        import_form: form
      )

    ~H"""
    <.sheet
      id="import-cli-sheet"
      width={:panel}
      desk={:drawer}
      close="close_import_sheet"
      detents={[:large]}
      pad={false}
      role="dialog"
      aria-labelledby="import-cli-title"
    >
      <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
        <div class="min-w-0">
          <h2 id="import-cli-title" class="text-body font-semibold text-ink">
            Import CLI session
          </h2>
          <p class="text-meta text-graphite">
            {if @there,
              do:
                "Open a Claude, Codex, Antigravity, or Grok session of #{@there} as a thread there.",
              else: "Open a local Claude, Codex, Antigravity, or Grok session as a thread."}
          </p>
        </div>
        <.icon_button
          id="import-cli-close"
          icon="hero-x-mark"
          label="Close"
          phx-click="close_import_sheet"
        />
      </header>

      <div class="flex min-h-0 flex-1 flex-col gap-5 overflow-y-auto px-4 py-4">
        <.refusal :if={@sheet.error} id="import-cli-error">{@sheet.error}</.refusal>

        <.form
          for={@import_form}
          id="import-cli-inspect-form"
          phx-change="import_cli_change"
          phx-submit="inspect_import_source"
          class="grid gap-3 rounded-xl border border-line bg-tray p-3.5"
        >
          <.picker
            :if={@machine_options}
            field={@import_form[:machine]}
            id="import-cli-machine"
            label="Machine"
            options={@machine_options}
          />
          <.linked_note
            :if={@sheet.note}
            id="import-cli-note"
            name={@there}
            text={@sheet.note}
            class=""
          />
          <div class="grid gap-2">
            <.picker
              field={@import_form[:project_id]}
              id="import-cli-project"
              label="Project"
              options={@project_options}
            />
            <div>
              <span class="mb-1.5 block text-meta font-semibold text-ink-2">Attach mode</span>
              <.segmented
                id="import-cli-mode"
                label="Attach mode"
                value={Atom.to_string(@sheet.mode)}
                name="mode"
                on_pick="import_cli_mode"
                size="sm"
                options={[
                  %{value: "native", label: "Resume"},
                  %{value: "handoff", label: "Handoff"}
                ]}
              />
            </div>
          </div>

          <div class="grid gap-2 sm:grid-cols-3">
            <div class="sm:col-span-2">
              <.input
                field={@import_form[:source]}
                id="import-cli-source"
                label="File path or session ID"
                placeholder="/path/to/session.jsonl or session ID"
                autocomplete="off"
              />
            </div>
            <.picker
              field={@import_form[:harness]}
              id="import-cli-harness"
              label="Harness"
              options={@harness_options}
            />
          </div>

          <div class="flex items-center justify-end gap-2">
            <.button
              id="import-cli-find"
              type="submit"
              intent={:secondary}
              size="sm"
              phx-disable-with="Checking"
              disabled={@busy?}
            >
              {if @sheet.asking == :find, do: "Checking", else: "Find session"}
            </.button>
          </div>
        </.form>

        <section
          :if={@sheet.inspected}
          id="import-cli-inspected"
          class="rounded-xl border border-line bg-raised p-3.5 shadow-hairline"
        >
          <div class="flex flex-wrap items-start justify-between gap-2">
            <div class="min-w-0 flex-1">
              <p class="flex flex-wrap items-center gap-1.5 text-body-sm font-semibold text-ink">
                <.harness_name harness={@sheet.inspected.harness} />
                <span :if={@sheet.inspected.profile} class="text-meta font-normal text-graphite">
                  {@sheet.inspected.profile}
                </span>
              </p>
              <p
                :if={@sheet.inspected.first_prompt}
                class="mt-1 line-clamp-2 text-body-sm text-ink-2"
              >
                {@sheet.inspected.first_prompt}
              </p>
              <p class="mt-1 truncate font-mono text-caption text-graphite">
                {@sheet.inspected.cwd || @sheet.inspected.path}
              </p>
              <p class="mt-1 text-caption text-graphite tabular-nums">
                {import_entry_meta(@sheet.inspected)}
              </p>
            </div>
            <.button
              id="import-cli-open-inspected"
              type="button"
              intent={:primary}
              size="sm"
              phx-click="attach_inspected_cli"
              disabled={@busy?}
            >
              Open as thread
            </.button>
          </div>
        </section>

        <section id="import-cli-discovered" class="grid gap-2.5">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <h3 class="text-meta font-semibold text-ink-2">
              {if @there, do: "Sessions on " <> @there, else: "Recent local sessions"}
            </h3>
            <.button
              :if={@there}
              id="import-cli-search-there"
              type="button"
              intent={:secondary}
              size="xs"
              phx-click="refresh_import_cli"
              disabled={@busy?}
            >
              <.icon name="hero-magnifying-glass-mini" class="size-3.5" /> Search
            </.button>
            <.button
              :if={!@there}
              id="import-cli-refresh"
              type="button"
              intent={:tertiary}
              size="xs"
              phx-click="refresh_import_cli"
              disabled={@sheet.loading?}
            >
              <.icon name="hero-arrow-path-mini" class="size-3.5" /> Refresh
            </.button>
          </div>

          <.form
            :if={@sheet.entries != []}
            for={@import_form}
            id="import-cli-filter-form"
            phx-change="import_cli_change"
          >
            <.input
              bare
              id="import-cli-search"
              field={@import_form[:q]}
              type="search"
              size="sm"
              placeholder="Filter by prompt, folder, or harness"
              aria-label="Filter discovered CLI sessions"
              autocomplete="off"
              phx-debounce="150"
            />
          </.form>

          <p
            :if={@sheet.loading?}
            id="import-cli-loading"
            class="flex items-center gap-2 py-4 text-body-sm text-graphite"
          >
            <.spinner size="sm" /> Scanning local CLI sessions
          </p>

          <p
            :if={@sheet.asking in [:search, :attach]}
            id="import-cli-asking"
            role="status"
            class="flex items-center gap-2 py-4 text-body-sm text-graphite"
          >
            <.spinner size="sm" />
            {if @sheet.asking == :search, do: "Searching " <> @there, else: "Opening on " <> @there}
          </p>

          <p
            :if={not @sheet.loading? and @entries == [] and not @busy?}
            id="import-cli-empty"
            class="rounded-xl border border-line bg-tray px-3.5 py-4 text-body-sm text-graphite"
          >
            {import_empty(@sheet)}
          </p>

          <ul
            :if={not @sheet.loading? and @entries != []}
            id="import-cli-list"
            class="divide-y divide-line overflow-hidden rounded-xl border border-line bg-raised"
          >
            <li
              :for={{entry, idx} <- Enum.with_index(@entries)}
              id={"import-cli-row-" <> Integer.to_string(idx)}
              class="flex flex-wrap items-center gap-3 px-3.5 py-2.5"
            >
              <div class="min-w-0 flex-1">
                <p class="flex flex-wrap items-center gap-1.5 text-meta">
                  <.harness_name harness={entry.harness} class="font-semibold text-ink" />
                  <span :if={entry.profile} class="text-graphite">{entry.profile}</span>
                  <span :if={entry.live?} class="text-live-ink font-medium">Live</span>
                </p>
                <p class="truncate text-body-sm text-ink">
                  {entry.first_prompt || entry.cwd || entry.session_id}
                </p>
                <p class="truncate text-caption text-graphite tabular-nums">
                  {import_entry_meta(entry)}
                </p>
              </div>
              <.button
                id={"import-cli-open-" <> Integer.to_string(idx)}
                type="button"
                intent={:secondary}
                size="sm"
                phx-click="attach_cli_session"
                phx-value-index={idx}
                disabled={@busy?}
              >
                Open as thread
              </.button>
            </li>
          </ul>
        </section>
      </div>
    </.sheet>
    """
  end

  defp import_empty(%{entries: [_ | _]}), do: "No discovered sessions match that filter."

  defp import_empty(%{machine: ""}),
    do: "No local CLI sessions found. Paste a file path or session ID above."

  defp import_empty(%{searched?: true, machine: name}),
    do: "No CLI sessions found on #{name}. Paste a file path or session ID of that machine above."

  defp import_empty(%{machine: name}), do: "Search #{name} to see its CLI sessions."

  defp import_entry_meta(entry) do
    parts =
      [
        entry[:cwd] && Path.basename(entry.cwd),
        is_integer(entry[:turn_count]) && "#{entry.turn_count} turns",
        entry[:modified_at] && Stamp.stamp(entry.modified_at)
      ]
      |> Enum.reject(&(&1 in [nil, false, ""]))

    Enum.join(parts, " · ")
  end

  defp kinds, do: @kinds

  # "2 extractor sessions match. Kind hides them by default." on a filtered
  # page, "Kind hides 2 extractor sessions by default." on a bare one.
  defp hidden_line(hidden, filtered?) do
    n = total(hidden)

    what =
      Enum.map_join(hidden, " and ", fn {kind, k} ->
        "#{k} #{kind} #{if k == 1, do: "session", else: "sessions"}"
      end)

    if filtered?,
      do:
        "#{what} #{if n == 1, do: "matches", else: "match"}, but the Kind filter hides #{if n == 1, do: "it", else: "them"}.",
      else: "The Kind filter hides #{what} by default."
  end

  defp total(hidden), do: hidden |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  # The same filters with Kind on the one hidden kind, or on every kind.
  defp show_hidden(filters, hidden) do
    kind =
      case hidden do
        [{kind, _n}] -> Atom.to_string(kind)
        _both -> "all"
      end

    query =
      for key <- @filters,
          value = if(key == "kind", do: kind, else: filters[key]),
          value != "",
          do: {key, value}

    ~p"/sessions?#{query}"
  end

  defp harnesses, do: @harnesses
end
