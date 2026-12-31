defmodule OnticWeb.ProjectLive.Backfill do
  @moduledoc """
  The Backfill tab (?tab=backfill, ontic.repo_backfill.tab), on a project
  with no handover. Four steps, each an `OnticWeb.HandoverComponents`
  step with its anchor:

    1. Sessions (#bf-sessions): Scan sessions finds the repo's Claude,
       Codex, Antigravity and Grok sessions on this machine and on the owner's
       other machines (`Ontic.Fleet.SessionPull.scan/1`) off the page,
       with one summary per machine and its notes; each row wears its
       harness's mark, a filter shows one harness at a time, and the list
       pre-selects the recent, settled, new, one-repo ones of the
       project's domain; Import selected enqueues one
       `Ontic.Jobs.Backfill.ImportSessions` job and shows its progress.
    2. Sources (#hs-sources): their own list of Slack channels (resolved
       through mcpd's channel list), bw boards of the project's domain,
       Jira filters (work only) and file folders, saved as a proposed
       list through `Ontic.Sources.propose_list/3`, or Ask <lead> to
       propose sources.
    3. Backfill (#hs-backfill): before the run, what it will read and
       Start backfill (#bf-start), which approves the waiting list and
       calls `Ontic.Backfill.start/1`. Nothing else starts a run. Then the
       run's progress and failed parts with Retry, or "Queued behind
       <project>" while its pass waits for a slot behind another project's
       backfill. Once the run is done, sessions and sources added since show
       as ready, and #bf-continue ("Backfill 2 new sessions and 1 new source")
       approves a waiting list and starts the next pass
       (`Ontic.Backfill.continue/2`), with the #bf-refresh switch to check
       the sources it already read for updates too. With nothing new,
       #bf-check-sources ("Check 3 sources for updates") starts a pass that
       reads only what those sources added since.
    4. Digest (#hs-digest): counts, review links, merges and Thumbs up.

  While a pass runs (`Ontic.Backfill.active_run?/1`) the sessions and the
  sources stay open, and the steps say that a change waits for the next
  pass. The run, the list and the digest come from
  `OnticWeb.ProjectLive.Handover.load/2` (its `hs_` assigns and `hs-`
  events: Retry, Add board and retry, Thumbs up, Merge, Keep separate);
  this tab's own state is `bf_`, its events `bf-` and its messages
  `{:backfill_tab, _}`. `OnticWeb.ProjectLive` hands it all three.
  """
  use OnticWeb, :html

  import Phoenix.LiveView,
    only: [cancel_async: 2, connected?: 1, push_navigate: 2, put_flash: 3, start_async: 3]

  import OnticWeb.HandoverComponents
  import OnticWeb.ShellComponents, only: [lamp: 1]
  import OnticWeb.ProjectComponents, only: [size: 1, number: 1]

  require Logger

  alias Ontic.{
    Archive,
    Backfill,
    Bw,
    ExternalSessions,
    Instances,
    Ledger,
    Pending,
    Repo,
    Runtime,
    Sources
  }

  alias Ontic.Backfill.{Chunker, Reader, SessionDiscovery}
  alias Ontic.Bw.Boards
  alias Ontic.ExternalSessions.Attach
  alias Ontic.Projects.{Lead, LeadPin}
  alias Ontic.Repos.{Catalog, Domain}
  alias Ontic.Fleet.SessionPull
  alias Ontic.Sources.Fetch
  alias Ontic.Jobs.Backfill.ImportSessions
  alias Ontic.Stamp
  alias OnticWeb.ProjectLive.AskThere
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab

  @big_run 300
  @slack_pages 10

  ## State

  @doc "The tab's own assigns before the first load, all prefixed bf_. Reads nothing."
  @spec mount(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def mount(socket) do
    assign(socket,
      bf_scan: nil,
      bf_selected: MapSet.new(),
      bf_import: nil,
      bf_importing: false,
      bf_archive: nil,
      bf_estimate: nil,
      bf_kind: "slack",
      bf_value: "",
      bf_source_error: nil,
      bf_resolving: false,
      bf_board: nil,
      bf_tick: false,
      bf_harness: "all",
      bf_pending: nil
    )
  end

  @doc "Reads the tab: the run, list and digest, the archive, an import in flight and the estimate."
  @spec load(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: %{project: project}} = socket, item_id) do
    socket
    |> HandoverTab.load(item_id)
    |> assign(
      bf_archive: Archive.for_project(project),
      bf_importing: ImportSessions.active?(project),
      bf_board: socket.assigns.bf_board || board_default(project)
    )
    |> pending()
    |> estimate()
    |> tick()
  end

  # What a done run, or one whose start failed, has not read yet: for
  # Backfill new inputs and for the sources it already read. `refresh`
  # holds the approved sources the run read, for Check sources for updates,
  # and `check?` the switch that adds them to a pass of new inputs.
  defp pending(%{assigns: %{hs_run: %{status: status, run: run}, project: project}} = socket)
       when status in [:done, :start_failed] do
    check? = match?(%{check?: true}, socket.assigns.bf_pending)

    assign(socket,
      bf_pending:
        project
        |> Backfill.pending_inputs()
        |> Map.merge(%{
          refresh: Backfill.refreshable(run, Sources.approved_list(project)),
          check?: check?
        })
    )
  end

  defp pending(socket), do: assign(socket, bf_pending: nil)

  @doc "Cancels the tab's reads when the owner leaves it."
  @spec leave(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def leave(socket) do
    socket
    |> cancel_async({:backfill_tab, :scan})
    |> cancel_async({:backfill_tab, :estimate})
    |> cancel_async({:backfill_tab, :slack})
    |> mount()
  end

  # The repo's own checkout, when it is a bw board, fills the board field.
  defp board_default(project) do
    with key when is_binary(key) <- project.repo_key,
         %{path: path} <- Catalog.by_key(key),
         true <- Bw.board?(path) do
      path
    else
      _ -> nil
    end
  end

  defp estimate(%{assigns: %{hs_run: %{run: nil}, bf_archive: archive}} = socket) do
    sources = length(draft_sources(socket.assigns.hs_list))

    case archive do
      nil ->
        assign(socket, bf_estimate: count(nil, sources))

      archive ->
        socket
        |> assign(bf_estimate: :loading)
        |> start_async({:backfill_tab, :estimate}, fn -> count(archive, sources) end)
    end
  end

  defp estimate(socket), do: assign(socket, bf_estimate: nil)

  @doc """
  What a first run would read: the sessions of `archive` and `sources` sources, with the chunks the
  start job will make, one file at a time by the token budget as `Ontic.Backfill.begin/1` reads them.
  """
  @spec count(map() | nil, non_neg_integer()) :: map()
  def count(nil, sources), do: %{sessions: 0, records: 0, chunks: 0, sources: sources}

  def count(archive, sources) do
    chunks =
      archive.files
      |> Enum.map(fn file ->
        case Reader.file_records(file) do
          {:ok, records} -> length(Chunker.chunk(records, Backfill.limits().chunk_tokens))
          {:error, _why} -> 0
        end
      end)
      |> Enum.sum()

    %{
      sessions: length(archive.files),
      records: archive.record_count,
      chunks: chunks,
      sources: sources
    }
  end

  defp tick(socket) do
    running? =
      match?(%{status: s} when s in [:starting, :running, :merging], socket.assigns.hs_run)

    if running? and socket.assigns[:tab] == "backfill" and connected?(socket) and
         not socket.assigns.bf_tick do
      Process.send_after(self(), {:backfill_tab, :tick}, 1_000)
      assign(socket, bf_tick: true)
    else
      socket
    end
  end

  defp draft_sources(%{status: status, sources: sources}) when status in [:proposed, :approved],
    do: sources

  defp draft_sources(_list), do: []

  ## Events

  @doc "The tab's events, all named bf-..."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("bf-scan", _params, %{assigns: %{project: project}} = socket) do
    {:noreply,
     socket
     |> assign(bf_scan: :scanning)
     |> start_async({:backfill_tab, :scan}, fn -> SessionPull.scan(project) end)}
  end

  def handle_event("bf-toggle", %{"key" => key}, socket) do
    %{bf_scan: scan, bf_selected: selected} = socket.assigns
    {:noreply, assign(socket, bf_selected: toggle(scan, selected, key))}
  end

  def handle_event("bf-refresh", _params, %{assigns: %{bf_pending: %{} = pending}} = socket),
    do: {:noreply, assign(socket, bf_pending: Map.update(pending, :check?, true, &(not &1)))}

  def handle_event("bf-harness", %{"harness" => harness}, socket)
      when harness in ~w(all claude codex antigravity grok),
      do: {:noreply, assign(socket, bf_harness: harness)}

  def handle_event(
        "bf-open-thread",
        %{"key" => session_key},
        %{assigns: %{project: project}} = socket
      ) do
    session = List.first(picked(socket.assigns.bf_scan, [session_key]))

    case session && attach_discovered_session(session, project) do
      {:ok, thread} ->
        {:noreply, push_navigate(socket, to: "/chat/" <> thread.id)}

      {:error, {:refused, msg}} when is_binary(msg) ->
        {:noreply, put_flash(socket, :error, msg)}

      {:error, _reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not open that session as a thread. Try again.")}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("bf-import", _params, %{assigns: %{project: project}} = socket) do
    sessions = picked(socket.assigns.bf_scan, socket.assigns.bf_selected)

    case sessions != [] && ImportSessions.enqueue(project, sessions) do
      false ->
        {:noreply, socket}

      {:ok, _job} ->
        {:noreply,
         assign(socket,
           bf_importing: true,
           bf_selected: MapSet.new(),
           bf_import: %{imported: [], skipped: [], failed: [], total: length(sessions)}
         )}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "The import did not start. Try again.")}
    end
  end

  def handle_event("bf-kind", %{"kind" => kind}, socket)
      when kind in ~w(slack bw jira artifacts) do
    value = if kind == "bw", do: socket.assigns.bf_board || "", else: ""
    {:noreply, assign(socket, bf_kind: kind, bf_value: value, bf_source_error: nil)}
  end

  def handle_event("bf-source-change", %{"source" => %{"value" => value}}, socket),
    do: {:noreply, assign(socket, bf_value: value, bf_source_error: nil)}

  def handle_event("bf-add-source", %{"source" => %{"value" => value}}, socket) do
    value = String.trim(value)
    socket = assign(socket, bf_value: value)

    if socket.assigns.bf_kind == "slack" and value != "" do
      {:noreply,
       socket
       |> assign(bf_resolving: true, bf_source_error: nil)
       |> start_async({:backfill_tab, :slack}, fn -> resolve_slack(value) end)}
    else
      case find_source(socket.assigns.bf_kind, value, socket.assigns.project) do
        {:ok, source} -> {:noreply, added(socket, source)}
        {:error, why} -> {:noreply, assign(socket, bf_source_error: why)}
      end
    end
  end

  def handle_event("bf-remove-source", %{"i" => i}, %{assigns: %{project: project}} = socket) do
    case remove_source(project, socket.assigns.hs_list, i) do
      :ok -> {:noreply, reload(socket)}
      :none -> {:noreply, socket}
      {:error, why} -> {:noreply, put_flash(socket, :error, why)}
    end
  end

  def handle_event("bf-ask-pm", _params, %{assigns: %{led_there: %{machine: machine}}} = socket) do
    pm = AskThere.pm(socket.assigns)
    said = pm && "Asked #{pm.name} on #{machine}. It answers in its thread there."
    {:noreply, AskThere.ask(socket, sources_there(socket.assigns.project), said || "", "")}
  end

  def handle_event("bf-ask-pm", _params, %{assigns: %{project: project}} = socket) do
    lead = socket.assigns[:lead_chat] || socket.assigns[:lead]
    name = (lead && lead.name) || "The PM"

    case ask_lead(project) do
      :ok ->
        {:noreply,
         put_flash(socket, :info, "Asked #{name}. Its list shows here when it proposes one.")}

      {:error, why} ->
        {:noreply, put_flash(socket, :error, "#{name} did not get your request: #{why}")}
    end
  end

  def handle_event("bf-continue", params, %{assigns: %{project: project}} = socket) do
    refresh? =
      params["refresh_sources"] == "true" or match?(%{check?: true}, socket.assigns.bf_pending)

    {:noreply, socket |> told(go_on(project, refresh?)) |> reload()}
  end

  def handle_event("bf-start", _params, %{assigns: %{project: project}} = socket),
    do: {:noreply, socket |> told(start(project)) |> reload()}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @doc "The sessions of `scan` that `keys` name, as the rows name them."
  @spec picked(term(), Enumerable.t()) :: [map()]
  def picked(scan, keys), do: for(h <- hosts(scan), s <- h.sessions, key(s) in keys, do: s)

  @doc "`selected` with the row `key` picked or left out. Only a session that can be imported is picked."
  @spec toggle(term(), MapSet.t(), String.t()) :: MapSet.t()
  def toggle(scan, selected, key) do
    cond do
      key in selected -> MapSet.delete(selected, key)
      key in selectable(scan) -> MapSet.put(selected, key)
      true -> selected
    end
  end

  @doc "The keys of the sessions that a scan picks for the owner."
  @spec preselected([map()]) :: MapSet.t()
  def preselected(hosts),
    do: for(h <- hosts, s <- h.sessions, s.checked?, into: MapSet.new(), do: key(s))

  @doc """
  The filter `current` when `hosts` still have a session of it beside another harness, else "all".
  A filter on a harness this scan found no session of would hide them all, and one the scan hides
  (one harness or none) could not be cleared.
  """
  @spec harness_filter_for([map()], String.t()) :: String.t()
  def harness_filter_for(hosts, current) do
    present = for h <- hosts, s <- h.sessions, uniq: true, do: s.harness

    if length(present) > 1 and Enum.any?(present, &shown?(%{harness: &1}, current)),
      do: current,
      else: "all"
  end

  @doc "Takes the source at `i` off the project's `list`, or :none when it is not on it."
  @spec remove_source(Ontic.Projects.Project.t(), map() | nil, String.t()) ::
          :ok | :none | {:error, String.t()}
  def remove_source(project, list, i) do
    with %{status: status} = list when status in [:proposed, :approved] <- list,
         {i, ""} <- Integer.parse(i),
         true <- i in 0..(length(list.sources) - 1)//1 do
      rest = List.delete_at(list.sources, i)

      result =
        cond do
          rest == [] ->
            drop_list(list, project, "Removed the last source", "You removed every source.")

          status == :proposed and approved_sources?(project, rest) ->
            drop_list(list, project, "Removed the new sources", "You removed the new sources.")

          true ->
            Sources.propose_list(:owner, project, rest)
        end

      with {:error, _why} <- result, do: {:error, "The source was not removed. Try again."}
    else
      _ -> :none
    end
    |> then(&if(match?({:ok, _list}, &1), do: :ok, else: &1))
  end

  @doc "Adds `source` to the project's `list`, or says why not."
  @spec add_source(Ontic.Projects.Project.t(), map() | nil, map()) :: :ok | {:error, String.t()}
  def add_source(project, list, source) do
    sources = draft_sources(list)

    if Enum.any?(sources, &same?(&1, source)) do
      {:error, "That source is already on the list."}
    else
      case Sources.propose_list(:owner, project, sources ++ [source]) do
        {:ok, _list} -> :ok
        {:error, why} when is_binary(why) -> {:error, why}
        {:error, _why} -> {:error, "The source was not saved. Try again."}
      end
    end
  end

  @doc "The source of `kind` that the owner typed as `value`, or why there is none."
  @spec find_source(String.t(), String.t(), Ontic.Projects.Project.t()) ::
          {:ok, map()} | {:error, String.t()}
  def find_source(kind, "", _project), do: {:error, blank(kind)}
  def find_source("slack", value, _project), do: resolve_slack(value)
  def find_source(kind, value, project), do: source(kind, value, project)

  @doc "Asks the project's PM to propose sources, or says why it did not get that."
  @spec ask_lead(Ontic.Projects.Project.t()) :: :ok | {:error, String.t()}
  def ask_lead(project), do: tell_lead(project, propose_task(project))

  defp told(socket, :ok), do: socket
  defp told(socket, {:error, why}), do: put_flash(socket, :error, why)

  @doc "Start backfill: approves the waiting list and starts the run, or says why it did not start."
  @spec start(Ontic.Projects.Project.t()) :: :ok | {:error, String.t()}
  def start(project) do
    with :ok <- approve_waiting(project),
         {:ok, _run} <- Backfill.start(project, now: true) do
      :ok
    else
      {:error, :no_claude} -> {:error, HandoverTab.no_claude()}
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, _why} -> {:error, "The backfill did not start. Try again."}
    end
  end

  @doc """
  The next pass: approves the waiting list and reads what is new, with `refresh?` also what the
  sources it read before added since.
  """
  @spec go_on(Ontic.Projects.Project.t(), boolean()) :: :ok | {:error, String.t()}
  def go_on(project, refresh?) do
    with :ok <- approve_waiting(project),
         {:ok, _run} <- Backfill.continue(project, refresh_sources: refresh?) do
      :ok
    else
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, why} -> {:error, Backfill.continue_message(why)}
    end
  end

  defp attach_discovered_session(session, project) do
    opts =
      [project_id: project.id, harnesses: [session.harness]]
      |> then(fn o ->
        if is_binary(session[:profile]) and session.profile != "",
          do: Keyword.put(o, :profile, session.profile),
          else: o
      end)

    source =
      cond do
        is_binary(session[:path]) and ExternalSessions.valid_external_path?(session.path) ->
          session

        true ->
          case ExternalSessions.inspect_source(session.session_id, harnesses: [session.harness]) do
            {:ok, entry} -> entry
            {:error, reason} -> {:error, reason}
          end
      end

    case source do
      {:error, reason} -> {:error, reason}
      entry -> Attach.attach(entry, opts)
    end
  end

  defp reload(socket), do: load(socket, socket.assigns[:hs_item])

  defp approve_waiting(project) do
    case Sources.proposed_list(project) do
      nil ->
        :ok

      list ->
        case Sources.approve_list(:owner, list.id) do
          {:ok, _list} -> :ok
          {:error, _why} -> {:error, "The source list was not approved. Try again."}
        end
    end
  end

  # Removing the last source, or the last one added since the approved
  # list, leaves nothing to approve: the proposal is replaced and its item
  # settled, as a newer proposal would.
  defp drop_list(list, project, title, note) do
    Ledger.transact(:owner, "#{title} for #{project.name}", fn change ->
      list |> Ecto.Changeset.change(status: :replaced) |> Repo.update!()

      if item = list.item_id && Pending.get(list.item_id),
        do: Pending.settle!(change, item, note)

      {:ok, list}
    end)
  end

  defp added(socket, source) do
    case add_source(socket.assigns.project, socket.assigns.hs_list, source) do
      :ok ->
        socket
        |> assign(bf_value: "", bf_source_error: nil, bf_resolving: false)
        |> reload()

      {:error, why} ->
        assign(socket, bf_source_error: why, bf_resolving: false)
    end
  end

  # Whether `sources` is the approved list again, so a proposal would add
  # nothing.
  defp approved_sources?(project, sources) do
    case Sources.approved_list(project) do
      %{sources: approved} ->
        length(approved) == length(sources) and
          Enum.all?(sources, fn s -> Enum.any?(approved, &same?(&1, s)) end)

      nil ->
        false
    end
  end

  defp same?(a, b),
    do: a["kind"] == b["kind"] and (a["id"] || a["name"]) == (b["id"] || b["name"])

  defp blank("slack"), do: "Type a channel name or paste its link."
  defp blank("bw"), do: "Type the board's folder."
  defp blank("jira"), do: "Type the filter's id or its JQL."
  defp blank(_kind), do: "Type the folder's path."

  defp reason_text, do: "Added by #{Ontic.Identity.display_name()}"

  defp source("bw", value, project) do
    path = Path.expand(value)
    domain = board_domain(path)

    cond do
      not String.starts_with?(value, "/") and not String.starts_with?(value, "~") ->
        {:error, "A board is a folder's full path, starting with / or ~."}

      domain != project.domain ->
        {:error, "That is #{word(domain)} board, and this is #{word(project.domain)} project."}

      project.domain == :work and Bw.allow_path(path, {:agent, :work}) != :ok ->
        {:error, "That is a personal board, and this is a work project."}

      true ->
        case Bw.check_board(path) do
          :ok -> {:ok, %{"kind" => "bw", "name" => path, "reason" => reason_text()}}
          {:error, why} -> {:error, why}
        end
    end
  end

  defp source("jira", value, project) do
    if project.domain == :work,
      do: {:ok, %{"kind" => "jira", "name" => value, "reason" => reason_text()}},
      else: {:error, "Jira is work only."}
  end

  defp source("artifacts", value, _project) do
    path = Path.expand(value)

    cond do
      not String.starts_with?(value, "/") and not String.starts_with?(value, "~") ->
        {:error, "Type the folder's full path."}

      not File.dir?(path) ->
        {:error, "No folder at #{path}."}

      true ->
        {:ok, %{"kind" => "artifacts", "name" => path, "reason" => reason_text()}}
    end
  end

  defp word(:work), do: "a work"
  defp word(:personal), do: "a personal"

  @doc """
  A board's domain: the bw board list's, else the repo catalog's, else
  the domain rules' for that folder, which call an unknown folder
  personal. A work project takes only a board known to be work.
  """
  @spec board_domain(Path.t()) :: :work | :personal
  def board_domain(path) do
    boards = Boards.entries()

    case Enum.find(boards, &(Path.expand(&1.path) == path)) do
      %{domain: domain} when domain in [:work, :personal] ->
        domain

      _unlisted ->
        case Catalog.by_path(path) do
          %{domain: domain} when domain in [:work, :personal] ->
            domain

          entry ->
            {domain, _source} = Domain.classify(path, entry && entry[:remote_owner], boards)
            domain
        end
    end
  end

  ## Slack

  @doc """
  A Slack channel from what the owner typed: a name with or without #, an id,
  or a link. mcpd's `slack_channels_list` names it, so the list keeps both
  its id and its name. `{:ok, source}`, or `{:error, why}` in words.
  """
  @spec resolve_slack(String.t()) :: {:ok, map()} | {:error, String.t()}
  def resolve_slack(value) do
    want =
      case Regex.run(~r{/archives/([A-Z0-9]+)}, value) do
        [_, id] ->
          {:id, id}

        nil ->
          if Sources.slack_id?(value),
            do: {:id, value},
            else: {:name, value |> String.trim_leading("#") |> String.downcase()}
      end

    case find_channel(want, nil, 0) do
      {:ok, {id, name}} ->
        {:ok, %{"kind" => "slack", "id" => id, "name" => "#" <> name, "reason" => reason_text()}}

      :none ->
        {:error,
         "No Slack channel matches #{value}. Check the name, or paste the channel's link."}

      {:error, why} ->
        {:error, "Could not reach Slack: #{why}"}
    end
  end

  defp find_channel(_want, _cursor, @slack_pages), do: :none

  defp find_channel(want, cursor, page) do
    args =
      %{"channel_types" => "public_channel,private_channel", "limit" => 999}
      |> then(&if(cursor, do: Map.put(&1, "cursor", cursor), else: &1))

    case Fetch.call("slack_channels_list", args) do
      {:ok, text} ->
        found =
          Enum.find_value(String.split(text, "\n"), fn line ->
            case String.split(line, "\t") do
              [id, "#" <> name | _] -> if matches?(want, id, name), do: {id, name}
              _ -> nil
            end
          end)

        next =
          case Regex.run(~r/^next_cursor=(\S+)/m, text) do
            [_, next] -> next
            nil -> nil
          end

        cond do
          found -> {:ok, found}
          next -> find_channel(want, next, page + 1)
          true -> :none
        end

      {:error, why} ->
        {:error, why}
    end
  end

  defp matches?({:id, want}, id, _name), do: id == want
  defp matches?({:name, want}, _id, name), do: String.downcase(name) == want

  ## The lead

  @doc "The ask Ask <lead> to propose sources queues for the project's lead agent."
  @spec propose_task(Ontic.Projects.Project.t()) :: String.t()
  def propose_task(project) do
    # copy: agent. The lead agent reads this, so it names its tools.
    """
    #{Ontic.Identity.display_name()} is backfilling #{project.name} from the Claude sessions in its repo. Find the Slack channels, Jira filters, bw boards and file folders the work happened in (archive_search reads the sessions once they are imported), then call sources_propose_list for #{project.slug} with each source and why you picked it. #{Ontic.Identity.display_name()} edits the list and starts the backfill on the project's Backfill tab.\
    """
  end

  @doc "The same for a lead on another machine, whose list would not reach the backfill here."
  @spec sources_there(Ontic.Projects.Project.t()) :: String.t()
  def sources_there(project) do
    """
    I am backfilling #{project.name} on #{Ontic.Instances.name()} from the agents' sessions there. Which Slack channels, Jira filters, bw boards and file folders did the work happen in? Answer here with each one and why you picked it. I add them to the backfill on #{Ontic.Instances.name()} myself, so propose no list.\
    """
  end

  defp tell_lead(%{lead_agent_id: nil}, _text), do: {:error, "this project has no PM."}

  defp tell_lead(project, text) do
    result =
      with :here <- LeadPin.elsewhere(project) || :here,
           %{} = chat <- Lead.chat(project),
           {:ok, id} <- Lead.session(chat),
           do: Runtime.send_system(id, text, "backfill")

    case result do
      :ok -> :ok
      %{machine: machine} -> {:error, "its PM runs on #{machine}."}
      nil -> {:error, "this project has no PM yet."}
      {:error, {:refused, why}} when is_binary(why) -> {:error, why}
      {:error, _reason} -> {:error, "its chat session did not start. Try again."}
    end
  end

  ## Async results and messages

  @doc "The tab's async results, named `{:backfill_tab, _}`."
  @spec handle_async(term(), term(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_async({:backfill_tab, :scan}, {:ok, hosts}, socket) do
    hosts =
      Enum.map(hosts, fn host ->
        %{host | sessions: SessionDiscovery.import_state(socket.assigns.project, host.sessions)}
      end)

    {:noreply,
     assign(socket,
       bf_scan: %{hosts: hosts},
       bf_selected: preselected(hosts),
       bf_harness: harness_filter_for(hosts, socket.assigns.bf_harness)
     )}
  end

  def handle_async({:backfill_tab, :scan}, {:exit, reason}, socket) do
    Logger.warning("backfill scan stopped: #{inspect(reason)}")

    {:noreply,
     assign(socket, bf_scan: {:error, "The scan stopped before it finished. Scan again."})}
  end

  def handle_async({:backfill_tab, :estimate}, {:ok, estimate}, socket),
    do: {:noreply, assign(socket, bf_estimate: estimate)}

  def handle_async({:backfill_tab, :slack}, {:ok, {:ok, source}}, socket),
    do: {:noreply, added(socket, source)}

  def handle_async({:backfill_tab, :slack}, {:ok, {:error, why}}, socket),
    do: {:noreply, assign(socket, bf_source_error: why, bf_resolving: false)}

  def handle_async({:backfill_tab, _name}, _result, socket),
    do: {:noreply, assign(socket, bf_resolving: false, bf_estimate: nil)}

  @doc "The tab's messages: the lamp's tick and the import's progress."
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_info(:tick, socket),
    do: {:noreply, socket |> assign(bf_tick: false, hs_now: DateTime.utc_now()) |> tick()}

  def handle_info(
        {:import, project_id, report},
        %{assigns: %{project: %{id: project_id}}} = socket
      ) do
    total = (socket.assigns.bf_import || %{})[:total]
    socket = assign(socket, bf_import: Map.put(report, :total, total || count_report(report)))

    if report[:done] do
      archive = Archive.for_project(socket.assigns.project)

      scan =
        case socket.assigns.bf_scan do
          %{hosts: hosts} ->
            %{
              hosts:
                Enum.map(hosts, fn host ->
                  %{
                    host
                    | sessions:
                        SessionDiscovery.import_state(socket.assigns.project, host.sessions)
                  }
                end)
            }

          other ->
            other
        end

      {:noreply,
       socket
       |> assign(
         bf_importing: ImportSessions.active?(socket.assigns.project),
         bf_archive: archive,
         bf_scan: scan,
         bf_selected: MapSet.new()
       )
       |> estimate()}
    else
      {:noreply, assign(socket, bf_importing: true)}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp count_report(report),
    do:
      length(report.imported) + length(report.skipped) + length(report.failed) +
        if(report[:current], do: 1, else: 0)

  ## Selection

  defp hosts(%{hosts: hosts}), do: hosts
  defp hosts(_scan), do: []

  defp key(s), do: Enum.join([s.host, Atom.to_string(s.harness), s.profile, s.session_id], "|")

  # A row's DOM id part: the harness and the session id, so one id under
  # two harnesses never collides.
  defp dom(s), do: "#{s.harness}-#{s.session_id}"

  # A new session, or a grown one, whose import reads only its new part.
  defp importable?(s) do
    state = Map.get(s, :import_state, :new)
    not s.live? and not s.over_cap? and (state == :new or match?({:grew, _}, state))
  end

  defp selectable(scan), do: for(h <- hosts(scan), s <- h.sessions, importable?(s), do: key(s))

  ## Render

  attr :project, :map, required: true
  attr :pm, :map, default: nil, doc: "`OnticWeb.ProjectLive.AskThere.pm/1`"
  attr :stats, :map, required: true
  attr :scan, :any, required: true
  attr :selected, :any, required: true
  attr :import, :any, required: true
  attr :importing, :boolean, required: true
  attr :archive, :any, required: true
  attr :estimate, :any, required: true
  attr :kind, :string, required: true
  attr :value, :string, required: true
  attr :source_error, :string, default: nil
  attr :resolving, :boolean, required: true
  attr :list, :any, required: true
  attr :run, :map, required: true
  attr :failed_at, :map, default: %{}
  attr :unlisted, :map, default: %{}
  attr :no_board, :any, default: MapSet.new()
  attr :digest, :map, default: nil
  attr :now, DateTime, required: true
  attr :target, :string, default: nil
  attr :harness, :string, default: "all"
  attr :pending, :map, default: nil
  attr :on, :string, default: nil, doc: "this machine's name, for its tab in a frame elsewhere"

  def tab(assigns) do
    assigns =
      assign(assigns,
        locked: Backfill.active_run?(assigns.run[:run]),
        queued: (assigns.run[:queued_behind] || []) != [],
        base: "/projects/" <> assigns.project.slug,
        files: (assigns.archive && length(assigns.archive.files)) || 0
      )

    ~H"""
    <div class="mx-auto max-w-(--o-layout-object)">
      <ol id="backfill" class="flex flex-col gap-3">
        <.sessions_step
          project={@project}
          scan={@scan}
          selected={@selected}
          import={@import}
          importing={@importing}
          files={@files}
          locked={@locked}
          queued={@queued}
          base={@base}
          harness={@harness}
          there={@on}
        />
        <.sources_step
          project={@project}
          pm={@pm}
          list={@list}
          locked={@locked}
          queued={@queued}
          kind={@kind}
          value={@value}
          error={@source_error}
          resolving={@resolving}
          unlisted={@unlisted}
          no_board={@no_board}
          pending={@pending}
          target={@target == "hs-sources"}
          there={@on}
        />
        <.run_step
          project={@project}
          run={@run}
          list={@list}
          estimate={@estimate}
          failed_at={@failed_at}
          unlisted={@unlisted}
          no_board={@no_board}
          pending={@pending}
          now={@now}
          on={@on}
        />
        <HandoverTab.digest_step
          n={4}
          digest={@digest}
          stats={@stats}
          base={if !@on, do: @base}
          pm={@pm}
          target={@target == "hs-digest"}
        />
      </ol>
    </div>
    """
  end

  attr :project, :map, required: true
  attr :scan, :any, required: true
  attr :selected, :any, required: true
  attr :import, :any, required: true
  attr :importing, :boolean, required: true
  attr :files, :integer, required: true
  attr :locked, :boolean, required: true
  attr :queued, :boolean, default: false
  attr :base, :string, required: true
  attr :harness, :string, required: true
  attr :there, :string, default: nil, doc: "the linked machine that has the project"

  attr :alone?, :boolean,
    default: false,
    doc: "whether only that machine's own sessions are listed"

  @doc "The Sessions step, also of a project on a linked machine."
  def sessions_step(assigns) do
    assigns = assign(assigns, picked: MapSet.size(assigns.selected), hosts: hosts(assigns.scan))

    ~H"""
    <.hs_step
      id="bf-sessions"
      n={1}
      title="Sessions"
      state={
        cond do
          @picked > 0 -> :call
          true -> :active
        end
      }
    >
      <:lamp>
        <%= cond do %>
          <% @locked and @files > 0 and not @queued -> %>
            <.lamp id="bf-sessions-lamp" kind="done" variant={:text}>{@files} imported</.lamp>
          <% @importing -> %>
            <.lamp id="bf-sessions-lamp" kind="live" variant={:text}>Importing</.lamp>
          <% @files > 0 -> %>
            <.hs_lamp id="bf-sessions-lamp" lamp={{:quiet, "#{@files} imported"}} />
          <% true -> %>
            <.hs_lamp id="bf-sessions-lamp" lamp={{:quiet, "None imported"}} />
        <% end %>
      </:lamp>
      <:receipt :if={@locked}>
        <p id="bf-sessions-locked">
          <%= cond do %>
            <% @queued and @files > 0 -> %>
              Queued for backfill. What you import now is for the next pass.
            <% @queued -> %>
              Queued. What you import now is for the next pass.
            <% @files > 0 -> %>
              The backfill is reading these {@files} {plural(@files, "session")}. What you import now is for the next pass.
            <% true -> %>
              This pass reads no sessions. What you import now is for the next one.
          <% end %>
          <.link
            id="open-archive"
            navigate={@base <> "/archive"}
            class="font-semibold text-ink hover:underline"
          >
            Open archive
          </.link>
        </p>
      </:receipt>
      <%= if @project.repo_key do %>
        <p id="bf-sessions-lead" class="text-body-sm text-ink-2">
          Find the <.harness_name harness={:claude} />, <.harness_name harness={:codex} />,
          <.harness_name harness={:antigravity} /> and <.harness_name harness={:grok} />
          sessions that ran in this repo on {places(@there, @alone?)}, then import the ones to read.
        </p>
        <p :if={@alone?} id="bf-sessions-elsewhere" class="mt-1.5 text-meta text-graphite">
          Sessions of other machines are listed on {@there}.
        </p>
        <%= case @scan do %>
          <% :scanning -> %>
            <p id="bf-scanning" class="mt-3 flex items-center gap-2 text-body-sm text-graphite">
              <.spinner size="sm" /> Scanning {places(@there, @alone?)}
            </p>
          <% {:error, why} -> %>
            <p id="bf-scan-error" class="mt-3 text-body-sm text-stuck-ink">{why}</p>
          <% %{hosts: hosts} -> %>
            <ul id="bf-hosts" class="mt-3 flex flex-wrap gap-1.5">
              <li :for={h <- hosts} id={"bf-host-" <> h.host}>
                <.host_badge host={h} there={@there} />
              </li>
            </ul>
            <.harness_filter hosts={hosts} harness={@harness} />
            <.session_list
              hosts={hosts}
              selected={@selected}
              domain={@project.domain}
              harness={@harness}
              here={@there || Instances.name()}
            />
          <% nil -> %>
        <% end %>
        <div :if={@import} id="bf-import-status" class="mt-3 text-body-sm text-ink-2">
          <.import_line import={@import} importing={@importing} waits={@locked} />
        </div>
      <% else %>
        <p id="bf-no-repo" class="text-body-sm text-graphite">
          This project has no repo, so there are no sessions to find. Add sources below instead.
        </p>
      <% end %>
      <:foot :if={@project.repo_key}>
        <.link
          :if={@files > 0 and not @locked}
          id="open-archive"
          navigate={@base <> "/archive"}
          class="self-center text-body-sm font-semibold text-ink hover:underline"
        >
          Open archive
        </.link>
        <.button
          id="bf-scan"
          intent={:secondary}
          phx-click="bf-scan"
          disabled={@scan == :scanning}
          class="ml-auto"
        >
          <.icon name="hero-magnifying-glass-mini" class="size-4" />
          {if(@hosts == [], do: "Scan sessions", else: "Scan again")}
        </.button>
        <.button
          :if={@hosts != []}
          id="bf-import"
          intent={:secondary}
          phx-click="bf-import"
          disabled={@picked == 0}
        >
          <.icon name="hero-arrow-down-tray-mini" class="size-4" />
          {if(@picked == 0,
            do: "Import sessions",
            else: "Import #{@picked} #{plural(@picked, "session")}#{on(@there)}"
          )}
        </.button>
      </:foot>
    </.hs_step>
    """
  end

  defp places(nil, _alone?), do: "this machine and your other machines"
  defp places(there, true), do: there
  defp places(there, false), do: "#{there} and the machines linked to it"

  attr :host, :map, required: true
  attr :there, :string, default: nil

  defp host_badge(assigns) do
    ~H"""
    <span class="inline-flex flex-wrap items-center gap-x-1.5 rounded-md border border-line px-2 py-1 text-meta text-ink-2">
      <b class="font-semibold text-ink">{@host.host}</b>
      <.lamp kind={host_kind(@host)} variant={:text}>{host_word(@host, @there)}</.lamp>
      <span :for={note <- host_notes(@host)} class="text-graphite">· {note}</span>
    </span>
    """
  end

  # Green for a machine that answered, a turn diamond for one that waits
  # on the owner to update it, a quiet ring for the rest.
  defp host_kind(%{status: :ok}), do: "live"
  defp host_kind(%{status: :needs_update}), do: "turn"
  defp host_kind(_host), do: "quiet"

  defp host_word(%{status: :one_way}, "" <> _ = there), do: "#{there} takes nothing from it"
  defp host_word(%{status: :repo_not_on_host}, "" <> _), do: "Does not have the repo"
  defp host_word(host, _there), do: host_word(host)

  defp host_word(%{status: :ok, sessions: sessions}),
    do: "#{length(sessions)} #{plural(length(sessions), "session")}"

  defp host_word(%{status: :offline}), do: "Offline"
  defp host_word(%{status: :needs_update}), do: "Needs an update"
  defp host_word(%{status: :domain_excluded}), do: "Does not share this domain"
  defp host_word(%{status: :one_way}), do: "This machine takes nothing from it"
  defp host_word(%{status: :repo_not_on_host}), do: "Repo not on this machine"
  defp host_word(%{status: :no_remote_key}), do: "Repo has no remote to match"
  defp host_word(%{status: :domain_mismatch}), do: "Repo is in the other domain"
  defp host_word(%{status: :busy}), do: "Busy, scan again"
  defp host_word(%{error: why}) when is_binary(why), do: why
  defp host_word(_host), do: "Could not read"

  defp host_notes(host) do
    live = Enum.count(host.sessions, & &1.live?)
    big = Enum.count(host.sessions, & &1.over_cap?)

    Enum.reject(
      [
        host.skipped_ontic_sessions > 0 &&
          "#{host.skipped_ontic_sessions} Ontic #{plural(host.skipped_ontic_sessions, "session")} left out",
        live > 0 && "#{live} still being written",
        big > 0 && "#{big} over 512 MB",
        host.truncated && "stopped early, scan again for the rest"
      ] ++ Enum.map(Map.get(host, :notes, []), &note/1),
      &(&1 == false)
    )
  end

  defp note("Antigravity index unreadable"),
    do: "could not read the Antigravity index, so its sessions are missing"

  defp note(note), do: note

  attr :hosts, :list, required: true
  attr :harness, :string, required: true

  # One harness at a time, shown once the scan found sessions of two or
  # more.
  defp harness_filter(assigns) do
    present =
      for(h <- assigns.hosts, s <- h.sessions, uniq: true, do: s.harness)
      |> Enum.sort_by(&Enum.find_index(Archive.harnesses(), fn h -> h == &1 end))

    assigns =
      assign(assigns,
        options:
          [%{value: "all", label: "All"}] ++
            Enum.map(present, &%{value: Atom.to_string(&1), label: harness_text(&1), harness: &1}),
        show?: length(present) > 1
      )

    ~H"""
    <.segmented
      :if={@show?}
      id="bf-harness"
      label="Show sessions of"
      value={@harness}
      name="harness"
      on_pick="bf-harness"
      options={@options}
      wrap
      class="mt-3 w-fit max-w-full"
    />
    """
  end

  attr :hosts, :list, required: true
  attr :selected, :any, required: true
  attr :domain, :atom, required: true
  attr :harness, :string, required: true

  attr :here, :string,
    required: true,
    doc: "the machine that can open its own sessions as threads"

  defp session_list(assigns) do
    shown =
      for h <- assigns.hosts do
        %{h | sessions: Enum.filter(h.sessions, &shown?(&1, assigns.harness))}
      end

    all = for h <- assigns.hosts, s <- h.sessions, do: s

    assigns =
      assign(assigns,
        shown: shown,
        total: length(all),
        count: Enum.count(all, &shown?(&1, assigns.harness)),
        hidden_picked:
          Enum.count(
            all,
            &(not shown?(&1, assigns.harness) and MapSet.member?(assigns.selected, key(&1)))
          )
      )

    ~H"""
    <p :if={@harness != "all" and @total > 0} id="bf-filtered" class="mt-2 text-meta text-ink-2">
      Showing {@count} of {@total} {plural(@total, "session")}.<span :if={@hidden_picked > 0}> Import also brings in the {@hidden_picked} picked {plural(@hidden_picked, "session")} this filter hides.</span>
    </p>
    <div id="bf-list" class="mt-3 flex flex-col gap-3">
      <section :for={h <- @shown} :if={h.sessions != []} id={"bf-list-" <> h.host}>
        <h3 class="mb-1.5 text-caption font-semibold tracking-snug text-graphite">{h.host}</h3>
        <ul class="flex flex-col divide-y divide-line rounded-lg border border-line">
          <li
            :for={s <- h.sessions}
            id={"bf-s-" <> dom(s)}
            class={[
              "flex min-h-(--o-hit) items-start gap-2 px-3 py-2.5",
              importable?(s) && "hover:bg-hover"
            ]}
          >
            <label class={[
              "flex min-w-0 flex-1 items-start gap-3",
              importable?(s) && "cursor-pointer"
            ]}>
              <input
                :if={importable?(s)}
                type="checkbox"
                id={"bf-pick-" <> dom(s)}
                class="mt-1 size-4 shrink-0 accent-ink"
                checked={MapSet.member?(@selected, key(s))}
                phx-click="bf-toggle"
                phx-value-key={key(s)}
              />
              <.row_glyph :if={not importable?(s)} session={s} />
              <span class="grid min-w-0 flex-1 gap-0.5">
                <span class="flex flex-wrap items-center gap-x-2 gap-y-1">
                  <b class="text-body-sm font-semibold break-all text-ink">{s.worktree}</b>
                  <.harness_name harness={s.harness} class="text-meta" mark="size-3" />
                  <.profile_tag profile={s.profile} domain={s.profile_domain} />
                </span>
                <span class="text-meta text-ink-2">
                  {Stamp.range(s.first_at || s.modified_at, s.last_at)} · {size(s.size)}
                </span>
                <.row_state session={s} domain={@domain} />
              </span>
            </label>
            <.button
              :if={s.host == @here}
              id={"bf-open-thread-" <> dom(s)}
              type="button"
              intent={:tertiary}
              size="xs"
              phx-click="bf-open-thread"
              phx-value-key={key(s)}
              class="shrink-0"
            >
              Open as thread
            </.button>
          </li>
        </ul>
      </section>
      <p :if={Enum.all?(@hosts, &(&1.sessions == []))} id="bf-none" class="text-body-sm text-graphite">
        No sessions of this repo were found. They show here once you work in it with an agent.
      </p>
    </div>
    """
  end

  defp shown?(_session, "all"), do: true
  defp shown?(session, harness), do: Atom.to_string(session.harness) == harness

  attr :session, :map, required: true

  # What stands in a row's checkbox slot when it cannot be picked: a check
  # once imported, a live dot while Claude still writes it, a bar past the
  # size cap.
  defp row_glyph(assigns) do
    ~H"""
    <span
      id={"bf-glyph-" <> dom(@session)}
      class="mt-1 grid size-4 shrink-0 place-items-center"
      aria-hidden="true"
    >
      <%= cond do %>
        <% @session.import_state == :imported -> %>
          <.icon name="hero-check-circle-mini" class="size-4 text-live-ink" />
        <% @session.live? -> %>
          <i class="size-1.75 rounded-round bg-live shadow-glow-live"></i>
        <% true -> %>
          <.icon name="hero-no-symbol-mini" class="size-4 text-icon" />
      <% end %>
    </span>
    """
  end

  attr :session, :map, required: true
  attr :domain, :atom, required: true

  defp row_state(assigns) do
    ~H"""
    <%= cond do %>
      <% @session.import_state == :imported -> %>
        <.lamp kind="done" variant={:text}>Imported</.lamp>
      <% match?({:grew, _}, @session.import_state) and @session.live? -> %>
        <span class="flex flex-wrap items-center gap-x-1.5 text-meta text-graphite">
          <.lamp kind="live" variant={:text}>Still being written</.lamp>
          Its new part can be imported once it settles.
        </span>
      <% match?({:grew, _}, @session.import_state) and not @session.over_cap? -> %>
        <span
          id={"bf-grew-" <> dom(@session)}
          class="flex flex-wrap items-center gap-x-1.5 text-meta text-graphite"
        >
          <.lamp kind="quiet" variant={:text}>
            Grew by {size(elem(@session.import_state, 1))}
          </.lamp>
          Imported before. Pick it to import only the new part.
        </span>
      <% @session.live? -> %>
        <span class="flex flex-wrap items-center gap-x-1.5 text-meta text-graphite">
          <.lamp kind="live" variant={:text}>Still being written</.lamp>
          Import it once it settles.
        </span>
      <% @session.over_cap? -> %>
        <span class="text-meta text-graphite">Over 512 MB, too large to import</span>
      <% @session.profile_domain != @domain -> %>
        <span class="text-meta text-graphite">
          From a {@session.profile_domain} profile, so it is not picked for you
        </span>
      <% @session.multi_repo? -> %>
        <span class="text-meta text-graphite">
          It also worked in another repo, so it is not picked for you
        </span>
      <% not @session.recent? -> %>
        <span class="text-meta text-graphite">Older than 90 days</span>
      <% true -> %>
    <% end %>
    """
  end

  attr :import, :map, required: true
  attr :importing, :boolean, required: true
  attr :waits, :boolean, required: true

  defp import_line(assigns) do
    assigns =
      assign(assigns,
        done:
          length(assigns.import.imported) + length(assigns.import.skipped) +
            length(assigns.import.failed),
        problems: assigns.import.skipped ++ assigns.import.failed
      )

    ~H"""
    <%= cond do %>
      <% @importing and @waits -> %>
        <p id="bf-import-waits">The import starts when this pass ends. You can close this page.</p>
      <% @importing -> %>
        <p class="flex items-center gap-2">
          <.spinner size="sm" />
          Importing {min(@done + 1, @import.total || @done + 1)} of {@import.total || @done + 1}. You can close this page.
        </p>
      <% true -> %>
        <p>
          Imported {length(@import.imported)} {plural(length(@import.imported), "session")}.
          <span :if={@problems != []}>{length(@problems)} not imported:</span>
        </p>
        <ul :if={@problems != []} class="mt-1 flex flex-col gap-0.5 text-meta text-graphite">
          <li :for={p <- @problems}>{p.host}, {short(p.session_id)}: {p.why}</li>
        </ul>
    <% end %>
    """
  end

  defp short(id), do: String.slice(id, 0, 8)

  attr :project, :map, required: true
  attr :pm, :any, required: true
  attr :list, :any, required: true
  attr :locked, :boolean, required: true
  attr :queued, :boolean, default: false
  attr :kind, :string, required: true
  attr :value, :string, required: true
  attr :error, :string, default: nil
  attr :resolving, :boolean, required: true
  attr :unlisted, :map, required: true
  attr :no_board, :any, required: true
  attr :pending, :map, default: nil
  attr :target, :boolean, default: false
  attr :there, :string, default: nil, doc: "the linked machine that has the project"
  attr :offers, :list, default: nil, doc: "the kinds of source that can be added, all when nil"

  @doc "The Sources step, also of a project on a linked machine."
  def sources_step(assigns) do
    offers = assigns.offers || kinds(assigns.project)

    assigns =
      assign(assigns,
        sources: draft_sources(assigns.list),
        read: fn source -> assigns.pending != nil and source not in assigns.pending.sources end,
        kinds:
          for(
            {value, label} <- [
              {"slack", "Slack"},
              {"bw", "bw board"},
              {"jira", "Jira"},
              {"artifacts", "Files"}
            ],
            value in offers,
            do: %{value: value, label: label}
          )
      )

    ~H"""
    <.hs_step
      id="hs-sources"
      n={2}
      title="Sources to read"
      state={:active}
      target={@target}
    >
      <:lamp>
        <.hs_lamp
          id="hs-sources-lamp"
          lamp={
            cond do
              @locked and @sources != [] -> {:quiet, "#{length(@sources)} added"}
              @locked -> {:quiet, "None"}
              @sources != [] -> {:quiet, "#{length(@sources)} added"}
              true -> {:quiet, "Optional"}
            end
          }
        />
      </:lamp>
      <:receipt :if={@locked}>
        <p id="sources-locked">
          {cond do
            @sources == [] ->
              "This pass reads no sources. What you add now is for the next one."

            @queued ->
              "Queued for backfill. What you change now is for the next pass."

            true ->
              "The backfill is reading these #{length(@sources)} #{plural(length(@sources), "source")}. What you change now is for the next pass."
          end}
        </p>
      </:receipt>
      <p class="mb-3 text-body-sm text-ink-2">
        Add the Slack channels, boards and folders where this work happened. The backfill reads them with the sessions.
      </p>
      <ul
        :if={@sources != []}
        id="bf-sources"
        class="mb-3 flex flex-col divide-y divide-line rounded-lg border border-line"
      >
        <li
          :for={{source, i} <- Enum.with_index(@sources)}
          id={"bf-source-#{i}"}
          class="flex items-start gap-3 py-1.5 pr-1.5 pl-3"
        >
          <span class="grid min-w-0 flex-1 gap-0.5 py-1">
            <span class="flex flex-wrap items-center gap-x-2 text-caption font-semibold tracking-snug text-graphite">
              {kind_label(source["kind"])}
              <.lamp :if={@read.(source)} id={"bf-read-#{i}"} kind="done" variant={:text}>
                Read
              </.lamp>
            </span>
            <%= if source["kind"] in ["bw", "artifacts"] do %>
              <code class="font-mono text-body-sm break-words text-ink">
                {slashes(source["name"])}
              </code>
            <% else %>
              <b class="text-body-sm font-semibold break-all text-ink">{source["name"]}</b>
            <% end %>
          </span>
          <.icon_button
            id={"bf-remove-#{i}"}
            icon="hero-x-mark-mini"
            label={"Remove #{source["name"]}"}
            size="sm"
            phx-click="bf-remove-source"
            phx-value-i={i}
          />
        </li>
      </ul>
      <.segmented
        id="bf-kind"
        label="Kind of source"
        value={@kind}
        name="kind"
        on_pick="bf-kind"
        options={@kinds}
        size="sm"
        class="mb-2"
      />
      <.form
        for={%{}}
        as={:source}
        id="bf-source-form"
        phx-change="bf-source-change"
        phx-submit="bf-add-source"
        class="flex flex-wrap items-start gap-2"
      >
        <div class="min-w-0 grow basis-64">
          <.input
            type="text"
            id="bf-source-value"
            name="source[value]"
            value={@value}
            placeholder={placeholder(@kind, @there)}
            aria-label={placeholder(@kind, @there)}
            autocomplete="off"
          />
        </div>
        <.button id="bf-add" type="submit" disabled={@resolving} phx-disable-with="Adding">
          <%= if @resolving do %>
            <.spinner size="sm" /> Finding
          <% else %>
            <.icon name="hero-plus-mini" class="size-4" /> Add
          <% end %>
        </.button>
      </.form>
      <p :if={@error} id="bf-source-error" class="mt-2 text-meta text-stuck-ink">{@error}</p>
      <p :if={@kind == "slack"} id="bf-slack-note" class="mt-2 text-meta text-graphite">
        Reads the newest 1,000 messages per channel.
      </p>
      <p :if={@pm && @pm.machine} id="bf-list-there" class="mt-2 text-body-sm text-graphite">
        A list that {@pm.name} proposes on {@pm.machine} stays there, so add its sources here.
      </p>
      <:foot :if={@pm != nil}>
        <.button
          id="bf-ask-pm"
          aria-label={"Ask PM for sources, #{@pm.name}"}
          intent={:tertiary}
          phx-click="bf-ask-pm"
          class="max-w-full text-left"
        >
          <.icon name="hero-chat-bubble-left-ellipsis-mini" class="size-4 shrink-0" />
          <span class="whitespace-normal">Ask PM for sources</span>
        </.button>
      </:foot>
    </.hs_step>
    """
  end

  # A path that breaks only after a slash.
  defp slashes(path) do
    path
    |> String.split("/")
    |> Enum.map(&Phoenix.HTML.html_escape/1)
    |> Enum.intersperse(Phoenix.HTML.raw("/<wbr>"))
  end

  @doc "The kinds of source that `project` can have. Jira is work only."
  @spec kinds(map()) :: [String.t()]
  def kinds(%{domain: :work}), do: ~w(slack bw jira artifacts)
  def kinds(_personal), do: ~w(slack bw artifacts)

  defp placeholder("slack", _there), do: "#channel, its id or its link"
  defp placeholder("bw", nil), do: "The board's folder, as an absolute path"
  defp placeholder("bw", there), do: "The board's folder, as an absolute path on #{there}"
  defp placeholder("jira", _there), do: "Filter id or JQL"
  defp placeholder(_kind, there), do: "An absolute path on #{there || "this machine"}"

  attr :project, :map, required: true
  attr :run, :map, required: true
  attr :list, :any, required: true
  attr :estimate, :any, required: true
  attr :failed_at, :map, required: true
  attr :unlisted, :map, required: true
  attr :no_board, :any, required: true
  attr :pending, :map, default: nil
  attr :now, DateTime, required: true
  attr :n, :integer, default: 3
  attr :there, :string, default: nil, doc: "the linked machine that has the project"
  attr :login, :string, default: nil, doc: "the login the run reads with there"
  attr :on, :string, default: nil, doc: "the machine a start names, `there` unless told"

  @doc "The Backfill step, also of a project on a linked machine."
  def run_step(assigns) do
    # Start approves a waiting list, so a proposed one is enough to start.
    missing =
      case {Map.get(assigns.run, :missing, []), draft_sources(assigns.list)} do
        {missing, [_ | _]} -> List.delete(missing, :inputs)
        {missing, _sources} -> missing
      end

    assigns =
      assign(assigns,
        missing: missing,
        on: on(assigns.on || assigns.there),
        status: assigns.run[:status],
        stalled:
          match?(%{reading: %{stalled_at: _}}, assigns.run) and
            DateTime.after?(assigns.now, assigns.run.reading.stalled_at),
        fresh: fresh?(assigns.pending),
        refresh: (assigns.pending && assigns.pending[:refresh]) || []
      )

    ~H"""
    <.hs_step
      id="hs-backfill"
      n={@n}
      title="Backfill"
      state={
        case @status do
          :done -> if(@run.failed == [] and not @fresh, do: :done, else: :call)
          :start_failed -> :call
          :starting -> if(@stalled, do: :call, else: :active)
          :merging -> if(@run.merge_stopped, do: :call, else: :active)
          nil -> if(@missing == [], do: :call, else: :waiting)
          _running -> :active
        end
      }
    >
      <:lamp>
        <%= case @status do %>
          <% :merging when @run.merge_stopped -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={:your_call} />
          <% status when status in [:running, :merging] -> %>
            <.run_lamp run={@run} now={@now} />
          <% :starting when not @stalled -> %>
            <.running_lamp label="Reading" started_at={@run.started_at} now={@now} />
          <% status when status in [:starting, :start_failed] -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={:your_call} />
          <% :waiting -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={{:quiet, "Waiting"}} />
          <% :done when @fresh -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={{:quiet, "#{fresh_count(@pending)} new ready"}} />
          <% :done -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={{:done, Stamp.stamp(@run.finished_at, @now)}} />
          <% nil -> %>
            <.hs_lamp
              id="hs-backfill-lamp"
              lamp={if(@missing == [], do: :your_call, else: {:quiet, "Not yet"})}
            />
        <% end %>
      </:lamp>
      <:receipt :if={@status == :done}>
        <p id="backfill-done">
          Added {number(@run.facts)} {plural(@run.facts, "fact")}.
          <span :if={@fresh}>The last pass finished {Stamp.at(@run.finished_at, @now)}.</span>
          <span :if={@run.failed != []}>
            {length(@run.failed)} {plural(length(@run.failed), "part")} failed. Retry each one below.
          </span>
        </p>
        <p :if={@run.reason} id="backfill-note" class="mt-1">{@run.reason}</p>
        <%!-- A done step folds its foot away, so the refresh sits on its receipt. --%>
        <.button
          :if={not @fresh and @refresh != []}
          id="bf-check-sources"
          aria-label={"Check #{length(@refresh)} #{plural(length(@refresh), "source")} for updates"}
          intent={:secondary}
          size="sm"
          phx-click="bf-continue"
          phx-value-refresh_sources="true"
          class="mt-2"
        >
          <.icon name="hero-arrow-path-mini" class="size-4" />
          Check {length(@refresh)} {plural(length(@refresh), "source")}{@on}
        </.button>
      </:receipt>
      <%= cond do %>
        <% @status == nil -> %>
          <.estimate_line
            estimate={@estimate}
            missing={@missing}
            project={@project}
            login={@login}
          />
        <% @status == :starting and not @stalled -> %>
          <p id="backfill-reading" class="text-body-sm text-ink-2">
            Reading the sessions ({size(@run.reading.bytes)}). You can close this page, and the backfill keeps going.
          </p>
        <% @status in [:starting, :start_failed] -> %>
          <.failure id="backfill-error" there={@there} failure={start_failure(@project, @run)}>
            The backfill did not start. {start_reason(@run)}
            <:retry>
              <.button id="bf-start" size="sm" phx-click="bf-start">
                <.icon name="hero-arrow-path-mini" class="size-4" /> Retry
              </.button>
            </:retry>
          </.failure>
        <% true -> %>
          <.merge_failure
            :if={@run.merge_stopped}
            project={@project}
            run={@run}
            there={@there}
          />
          <.queued_line run={@run} />
          <p :if={@status == :waiting} id="backfill-waiting" class="mb-3 text-body-sm text-ink-2">
            {@login || Backfill.profile_label(@project)} has hit its usage limit. The backfill resumes on its own {Stamp.at(
              @run.wait_until,
              @now
            )}.
          </p>
          <.backfill_lines
            project={@project}
            status={@run}
            failed_at={@failed_at}
            unlisted={@unlisted}
            no_board={@no_board}
            sources={draft_sources(@list)}
            archive="Sessions"
            there={@there}
          />
          <p
            :if={@status in [:running, :merging] and not @run.merge_stopped}
            class="mt-3 flex items-start gap-1.5 text-meta text-graphite"
          >
            <.icon name="hero-shield-check-micro" class="mt-0.5 size-3.5 shrink-0" />
            <span>
              Ontic adds no facts until every source is read. Then it adds them in the order things happened.
            </span>
          </p>
      <% end %>
      <:foot :if={@status == :done and @fresh}>
        <label
          :if={@refresh != []}
          id="bf-refresh-row"
          class="flex min-w-0 items-center gap-2 text-body-sm text-ink-2"
        >
          <.switch
            id="bf-refresh"
            on={@pending.check?}
            label="Also check existing sources for updates"
            phx-click="bf-refresh"
          /> Also check existing sources for updates
        </label>
        <.button
          id="bf-continue"
          intent={:secondary}
          phx-click="bf-continue"
          class="ml-auto max-w-full text-left"
        >
          <.icon name="hero-play-mini" class="size-4 shrink-0" />
          <span class="whitespace-normal">{continue_label(@pending)}{@on}</span>
        </.button>
      </:foot>

      <:foot :if={@status == nil}>
        <.button
          id="bf-start"
          intent={:secondary}
          phx-click="bf-start"
          class="ml-auto"
        >
          <.icon name="hero-play-mini" class="size-4" /> Start backfill{@on}
        </.button>
      </:foot>
    </.hs_step>
    """
  end

  attr :estimate, :any, required: true
  attr :missing, :list, required: true
  attr :project, :map, required: true
  attr :login, :string, default: nil

  defp estimate_line(assigns) do
    ~H"""
    <%= cond do %>
      <% @missing != [] -> %>
        <p id="bf-missing" class="text-body-sm text-graphite">
          {Enum.map_join(@missing, " ", &Backfill.message/1)}
        </p>
      <% @estimate == :loading -> %>
        <p id="bf-estimate" class="flex items-center gap-2 text-body-sm text-graphite">
          <.spinner size="sm" /> Counting what it will read
        </p>
      <% is_map(@estimate) -> %>
        <p id="bf-estimate" class="text-body-sm text-ink-2">
          It will read {reads(@estimate)}.
        </p>
        <p :if={@estimate.chunks > big_run()} id="bf-big" class="mt-1.5 text-meta text-turn-ink">
          That is a large run, so it may wait for {@login || Backfill.profile_label(@project)}'s usage to reset.
        </p>
        <p class="mt-1.5 text-meta text-graphite">
          Nothing starts until you press Start backfill. While it runs, the sessions and sources are fixed.
        </p>
      <% true -> %>
    <% end %>
    """
  end

  defp big_run, do: @big_run

  # What a start reads is much, so it names the machine that does the work.
  defp on(nil), do: ""
  defp on(machine), do: " on " <> machine

  defp fresh?(%{files: files, sources: sources}), do: files != [] or sources != []
  defp fresh?(_pending), do: false

  defp fresh_count(%{files: files, sources: sources}), do: length(files) + length(sources)

  # "Backfill 2 new sessions", "Backfill 1 new source", or "Backfill 2 new
  # sessions and 1 new source".
  defp continue_label(%{files: files, sources: sources}) do
    {n, m} = {length(files), length(sources)}

    cond do
      m == 0 -> "Backfill #{n} new #{plural(n, "session")}"
      n == 0 -> "Backfill #{m} new #{plural(m, "source")}"
      true -> "Backfill #{n} new #{plural(n, "session")} and #{m} new #{plural(m, "source")}"
    end
  end

  # "2 sessions and 3 sources", leaving out a part that reads nothing.
  defp reads(e) do
    sessions = e.sessions > 0 && "#{e.sessions} #{plural(e.sessions, "session")}"

    sources = e.sources > 0 && "#{e.sources} #{plural(e.sources, "source")}"
    [sessions, sources] |> Enum.filter(& &1) |> Enum.join(" and ")
  end

  defp start_reason(%{status: :starting}),
    do: "Reading the sessions stopped, probably because Ontic restarted. Retry starts it again."

  defp start_reason(run), do: run.reason

  defp start_failure(project, %{run: run} = status) do
    %{
      what: "The backfill start on #{project.name}",
      error: "The backfill did not start. " <> (start_reason(status) || ""),
      at:
        if(status.status == :starting,
          do: status.reading && status.reading[:stalled_at],
          else: run.updated_at
        ),
      records: [{"project", project.slug}, {"backfill run", run.id}],
      modules: ["Ontic.Backfill", "Ontic.Jobs.Backfill.Start", "Ontic.Backfill.Reader"]
    }
  end
end
