defmodule Ontic.Sources do
  @moduledoc """
  The sources the backfill and the PM take facts from: Slack channels, Jira
  filters, bw boards and artifact locations.

    * `propose_list/3` - the PM's Proposed sources: one source list and one
      `handover_step` pending item listing each source with why it was
      picked. A newer proposal replaces a waiting one. On a project with no
      handover a list can change again once a backfill pass is done, as
      long as it keeps every source the run read
      (ontic.repo_backfill.incremental).
    * `approve_list/2` - the owner's approval, the only one that counts
      (ontic.backfill.source_list_approved_by_owner): it records the
      approved list, replaces the project's older approved one and settles
      the item in one change. An agent's approval is refused and changes
      nothing; a second approval changes nothing.
    * `read/2` - a live read of one source's text that stores nothing
      (ontic.backfill.sources_read_live). Jira reads run only for a session
      on a Jira-enabled profile. A
      source or upload of a project outside the session's scope reads as
      missing (ontic.domains.req.scoped_reads), and a file is read only
      under an approved artifact location, so no read reaches a transcript,
      the archive or a key file.
    * `search/3` - Slack's own search over the channels on a project's
      approved list, which stores nothing (ontic.backfill.sources_search_live).
    * `refresh/2` - adds a sources row for each item newer than the
      source's high-water mark in `source_marks` and moves the mark
      (ontic.backfill.refresh_on_ask_only), Slack thread replies included.
      A Slack row takes its channel's name from the list as its title
      (`slack_title/1`, ontic.backfill.slack_sources_titled). A session's
      call runs it, and so does `Ontic.Jobs.SourceRefresh` on a quiet
      cadence (ontic.backfill.refresh_scheduled). Either only adds sources
      rows: no extraction starts and no pending item opens.

  The fetching itself is `Ontic.Sources.Fetch`.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Bw, Domains, Ledger, Ontology, Pending, People, Projects, Repo, Uploads}
  alias Ontic.Repo.Dialect
  alias Ontic.Ontology.Source
  alias Ontic.Ops.Disk
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias Ontic.Sources.{Fetch, List}

  @kinds ~w(slack jira bw artifacts)
  @read_cap 40_000
  # Enough bytes for that many characters, or for as many as fit.
  @read_bytes 4 * @read_cap + 4

  # A Slack conversation id: C (channel), D (direct message) or G (group),
  # then capitals and digits with at least one digit.
  @slack_id ~r/\b[CDG](?=[A-Z0-9]*\d)[A-Z0-9]{8,}\b/

  # A Slack channel name written without its #.
  @channel_name ~r/^[a-z0-9][a-z0-9._-]*$/

  @doc "The source kinds a list may name."
  def kinds, do: @kinds

  ## The source list

  @doc """
  Proposes `sources` for `project` as `actor`. Each source is a map with
  kind (slack, jira, bw or artifacts), name and reason, and for Slack the
  channel's id when known. A bw source's name is a bw board's absolute
  path (`Ontic.Bw.board?/1`); any other name is refused with an error
  that names it and the configured boards, so the agent proposes again.
  Returns `{:ok, list}` with its pending item.

  It answers `{:error, :approved}` while a backfill pass runs, and on a
  handover project once a list is approved. On a project with no handover
  whose pass is done, a list that drops a source the run already read is
  refused with an error naming it, since the run's digest reads its list.
  """
  @spec propose_list(Ledger.actor(), Project.t(), [map()]) :: {:ok, List.t()} | {:error, term()}
  def propose_list(actor, %Project{} = project, sources) do
    with :ok <- open_list(project),
         {:ok, sources} <- validate(sources),
         sources = normalize(sources),
         :ok <- keeps_read(project, sources),
         :ok <- bw_boards(sources, Bw.scope(actor)),
         do: propose(actor, project, sources)
  end

  defp open_list(project) do
    cond do
      Ontic.Backfill.active_run?(project) -> {:error, :approved}
      Ontic.Handover.handover?(project) and approved_list(project) != nil -> {:error, :approved}
      true -> :ok
    end
  end

  defp keeps_read(project, sources) do
    case Ontic.Backfill.run_for(project) do
      nil ->
        :ok

      run ->
        run
        |> Ontic.Backfill.covered_sources()
        |> Enum.find(fn {kind, target} ->
          not Enum.any?(sources, &(&1["kind"] == kind and target in [&1["id"], &1["name"]]))
        end)
        |> case do
          nil ->
            :ok

          {_kind, target} ->
            {:error, "The backfill already read #{target}, so it stays on the list."}
        end
    end
  end

  # A bw source the backfill could never read is refused before the owner
  # sees it.
  defp bw_boards(sources, scope) do
    Enum.find_value(sources, :ok, fn
      %{"kind" => "bw", "name" => name} ->
        case Bw.check_board(name, scope) do
          :ok ->
            nil

          {:error, message} ->
            {:error, "#{message} Name a board from bw.list instead: #{board_list(scope)}."}
        end

      _source ->
        nil
    end)
  end

  defp board_list(scope) do
    case Bw.boards(scope) do
      [] -> "none is configured yet"
      boards -> Enum.join(boards, ", ")
    end
  end

  # A screen cut short twice writes nothing and answers its error.
  defp propose(actor, project, sources) do
    summary =
      "Approve the sources for #{project.name}: " <>
        Enum.map_join(sources, "; ", &List.line/1) <> "."

    actor
    |> Ledger.transact(
      "Proposed #{length(sources)} sources for #{project.name}",
      fn change ->
        for old <- proposed_lists(project) do
          old |> Ecto.Changeset.change(status: :replaced) |> Repo.update!()

          if item = old.item_id && Pending.get(old.item_id),
            do: Pending.settle!(change, item, "Replaced by a newer list.")
        end

        list = Repo.insert!(%List{project_id: project.id, sources: change.texts.sources})

        item =
          Pending.open!(actor, %{
            kind: :handover_step,
            summary: change.texts.summary,
            refs: %{
              "project_id" => project.id,
              "step" => "sources",
              "source_list_id" => list.id
            },
            offers: ["approve"],
            project_id: project.id
          })

        {:ok, list |> Ecto.Changeset.change(item_id: item.id) |> Repo.update!()}
      end,
      texts: %{sources: {List, :sources, sources}, summary: {Item, :summary, summary}}
    )
    |> case do
      {:ok, {_change, list}} -> {:ok, list}
      {:error, _reason} = error -> error
    end
  end

  defp validate(sources) when is_list(sources) and sources != [] do
    case Enum.find(sources, &(not valid_source?(&1))) do
      nil -> {:ok, sources}
      bad -> {:error, {:bad_source, bad}}
    end
  end

  defp validate(_sources), do: {:error, :no_sources}

  defp valid_source?(%{} = s) do
    s = stringify(s)
    s["kind"] in @kinds and present?(s["name"]) and present?(s["reason"])
  end

  defp valid_source?(_s), do: false

  defp normalize(sources) do
    for s <- sources, s = stringify(s) do
      base = %{
        "kind" => s["kind"],
        "name" => String.trim(s["name"]),
        "reason" => String.trim(s["reason"])
      }

      if present?(s["id"]), do: Map.put(base, "id", String.trim(s["id"])), else: base
    end
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc """
  The owner approves a proposed list, by its id or its pending item's id: one
  change, under the project's source list lock, records the approval,
  marks the project's older approved list replaced, so a project has at
  most one approved list, and settles the item. Only the owner approves:
  any other actor answers `{:error, :owner_only}` and nothing changes. A
  list already approved answers `{:ok, list}` and writes nothing.
  """
  @spec approve_list(Ledger.actor(), String.t()) :: {:ok, List.t()} | {:error, term()}
  def approve_list(actor, id) do
    with :ok <- owner_only(actor),
         %List{} = list <- find_list(id) || {:error, :not_found} do
      case list do
        %List{status: :approved} ->
          {:ok, list}

        %List{status: :replaced} ->
          {:error, :replaced}

        %List{status: :proposed} ->
          project = Repo.get!(Project, list.project_id)

          actor
          |> Ledger.transact("Approved the source list for #{project.name}", fn change ->
            Repo.advisory_lock!("source_list:" <> project.id)

            Repo.update_all(
              from(l in List,
                where: l.project_id == ^project.id and l.status == :approved and l.id != ^list.id
              ),
              set: [status: :replaced, updated_at: DateTime.utc_now()]
            )

            list =
              list
              |> Ecto.Changeset.change(status: :approved, approved_at: DateTime.utc_now())
              |> Repo.update!()

            if item = list.item_id && Pending.get(list.item_id),
              do: Pending.settle!(change, item, "Approved #{length(list.sources)} sources.")

            {:ok, list}
          end)
          |> unwrap()
          |> tap(fn result ->
            if match?({:ok, _}, result), do: Ontic.Jobs.SourceRefresh.ensure()
          end)
      end
    end
  end

  defp find_list(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(List, id) || Repo.one(from l in List, where: l.item_id == ^id)
      :error -> nil
    end
  end

  @doc "The project's approved source list, or nil."
  @spec approved_list(Project.t()) :: List.t() | nil
  def approved_list(%Project{id: id}) do
    Repo.one(from l in List, where: l.project_id == ^id and l.status == :approved, limit: 1)
  end

  @doc "The project's list waiting for the owner's approval, or nil."
  @spec proposed_list(Project.t()) :: List.t() | nil
  def proposed_list(project), do: project |> proposed_lists() |> Elixir.List.last()

  defp proposed_lists(%Project{id: id}) do
    Repo.all(
      from l in List,
        where: l.project_id == ^id and l.status == :proposed,
        order_by: [asc: l.inserted_at]
    )
  end

  ## Slack names

  @doc """
  The title a listed Slack channel gives the sources read from it: the
  entry's name, with # in front of a channel name written without one.
  A direct message keeps its name as written. A name that holds a Slack
  id gives no title, so no page shows the id. Any other kind gives nil.
  """
  @spec slack_title(map()) :: String.t() | nil
  def slack_title(%{"kind" => "slack", "name" => name} = entry) when is_binary(name) do
    name = String.trim(name)

    cond do
      name == "" or slack_id?(name) -> nil
      Regex.match?(@channel_name, name) and not dm_id?(entry["id"]) -> "#" <> name
      true -> name
    end
  end

  def slack_title(_entry), do: nil

  @doc """
  The titles of a list's Slack sources by the channel their sources'
  locators name: the entry's id, and its name, which a source carries when
  the entry has no id.
  """
  @spec slack_titles([map()]) :: %{String.t() => String.t()}
  def slack_titles(sources) do
    for %{"kind" => "slack"} = entry <- sources,
        title = slack_title(entry),
        key <- [entry["id"], entry["name"]],
        is_binary(key),
        into: %{},
        do: {key, title}
  end

  @doc "Whether text holds a Slack conversation id, such as C0BJ5MW8Y3Z or D0C77KN4DR8."
  @spec slack_id?(String.t()) :: boolean()
  def slack_id?(text) when is_binary(text), do: Regex.match?(@slack_id, text)

  @doc "Whether a Slack channel id names a direct message."
  @spec dm_id?(term()) :: boolean()
  def dm_id?("D" <> _ = id), do: slack_id?(id)
  def dm_id?(_id), do: false

  @doc "The refresh mark key of a listed source: its kind and the name it reads."
  @spec mark_key(map()) :: String.t()
  def mark_key(%{"kind" => kind} = source), do: "#{kind}:#{source["id"] || source["name"]}"

  @doc "The refresh mark key of a Slack thread: its channel and its parent's ts."
  @spec thread_key(String.t(), String.t()) :: String.t()
  def thread_key(channel, thread_ts), do: "slack_thread:#{channel}:#{thread_ts}"

  @doc """
  The project's refresh marks, mark key to a Slack ts or an ISO time: its
  `source_marks` rows over the marks `projects.refresh_marks` held before
  them, which nothing writes now.
  """
  @spec marks(Project.t()) :: %{String.t() => String.t()}
  def marks(%Project{} = project) do
    project = Repo.reload!(project)
    rows = Map.new(mark_rows(project), fn {key, {mark, _count}} -> {key, mark} end)
    Map.merge(project.refresh_marks || %{}, rows)
  end

  defp mark_rows(%Project{id: id}) do
    Repo.all(
      from m in "source_marks",
        where: m.project_id == type(^id, Ecto.UUID),
        select: {m.key, {m.mark, m.count}}
    )
    |> Map.new()
  end

  @doc """
  Moves the project's refresh marks to `marks`, mark key to a mark or to
  `{mark, count}` (a Slack thread's reply count). `source_marks` is not
  audited, so a mark that moves on every refresh writes no change row;
  inside a ledger change it commits or rolls back with it.
  """
  @spec put_marks!(Project.t(), map()) :: Project.t()
  def put_marks!(%Project{} = project, marks),
    do: write_marks!(project, marks, {:replace, [:mark, :count, :updated_at]})

  @doc """
  Writes `marks` as `put_marks!/2` does, but only under keys the project
  has no mark for yet. A Slack thread's starting mark `{parent ts, 0}`
  goes in this way, so it never takes back a mark a concurrent read
  moved past it.
  """
  @spec start_marks!(Project.t(), map()) :: Project.t()
  def start_marks!(%Project{} = project, marks), do: write_marks!(project, marks, :nothing)

  defp write_marks!(project, marks, _on_conflict) when marks == %{}, do: project

  defp write_marks!(%Project{id: id} = project, marks, on_conflict) do
    now = DateTime.utc_now()

    rows =
      for {key, value} <- marks do
        {mark, count} = if is_tuple(value), do: value, else: {value, nil}

        %{
          id: Dialect.stored_id(Ecto.UUID.generate(version: 7)),
          project_id: Dialect.stored_id(id),
          key: key,
          mark: mark,
          count: count,
          inserted_at: now,
          updated_at: now
        }
      end

    Repo.insert_all("source_marks", rows,
      on_conflict: on_conflict,
      conflict_target: [:project_id, :key]
    )

    project
  end

  ## Live reads

  @doc """
  Reads one source live and stores nothing. `spec` names a sources row
  (`%{"source" => id}`) or a source directly: `kind` slack with `channel`
  and `ts` or `thread_ts`, jira with `key`, bw with `board` and `id`,
  upload with `upload`, artifacts with `path`. Options:

    * `:scope` - the calling session's read scope, `{:agent, :work}` when
      not given. A sources row or an upload of a project the scope does not
      see reads as missing; one with no project counts as personal.
    * `:profile` - the calling session's profile. Jira needs work,
      or the default work profile on a profileless host.

  A file (kind artifacts, or a sources row of kind artifact) is read only
  when it is a .md, .txt or .vtt file at or under an artifacts location on
  the approved source list of a project the scope sees. A file that is not
  there reads "No file at <path>."; one Ontic is refused or cannot read
  reads "Could not read <path>: <why>." (ontic.platform.refused_read_shown).

  A read of a sources row counts toward its gone mark and nothing else:
  a definite not-found from the origin, read with the scope's own domain,
  goes to `Ontic.Ontology.source_gone/4`, and a read that succeeds clears
  the mark (`Ontic.Ontology.source_found/2`).
  """
  @spec read(map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def read(spec, opts \\ []) do
    scope = Keyword.get(opts, :scope, {:agent, :work})

    with {:ok, kind, locator} <- resolve(spec, scope),
         :ok <- jira_allowed(kind, opts[:profile], scope, opts[:harness]),
         {:ok, text} <- kind |> fetch_text(locator, scope) |> counted(spec, scope) do
      {text, more?} = if is_tuple(text), do: text, else: {text, false}
      cut? = more? or String.length(text) > @read_cap
      {:ok, %{kind: kind, text: String.slice(text, 0, @read_cap), cut: cut?}}
    end
  end

  # A sources row's read result, counted toward its gone mark, as words.
  defp counted(result, %{"source" => id}, {:agent, domain}) do
    case result do
      {:ok, _text} ->
        _ = Ontology.source_found(id)
        result

      {:error, {:not_found, text}} ->
        _ = Ontology.source_gone(id, {:not_found, text}, {:system, :sources}, domain: domain)
        {:error, text}

      error ->
        error
    end
  end

  defp counted({:error, {:not_found, text}}, _spec, _scope), do: {:error, text}
  defp counted(result, _spec, _scope), do: result

  defp resolve(%{"source" => id}, scope) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Source{} = source <- Repo.get(Source, uuid),
         true <- visible?(source.project_id, scope) do
      {:ok, source_kind(source.kind, source.locator), source.locator}
    else
      _ -> {:error, "No source has the id #{id}."}
    end
  end

  defp resolve(%{"kind" => "slack", "thread_ts" => ts} = spec, _scope)
       when is_binary(ts) and not is_map_key(spec, "ts"),
       do: {:ok, "slack_thread", Map.drop(spec, ["kind"])}

  defp resolve(%{"kind" => kind} = spec, _scope)
       when kind in ~w(slack jira bw upload artifacts),
       do: {:ok, kind, Map.drop(spec, ["kind"])}

  defp resolve(_spec, _scope),
    do:
      {:error,
       "Name a source: its id, or kind (slack, jira, bw, upload or artifacts) and where it is."}

  defp source_kind(kind, locator) when kind in [:slack_message, :slack_thread] do
    if kind == :slack_thread or locator["thread_ts"], do: "slack_thread", else: "slack"
  end

  defp source_kind(kind, _locator) when kind in [:jira_issue, :jira_comment], do: "jira"
  defp source_kind(:bw_ticket, _locator), do: "bw"
  defp source_kind(:upload, _locator), do: "upload"
  defp source_kind(:artifact, _locator), do: "artifacts"
  defp source_kind(kind, _locator), do: to_string(kind)

  defp jira_allowed("jira", profile, scope, harness) do
    if jira_profile?(profile, scope, harness),
      do: :ok,
      else: {:error, Ontic.Identity.jira_refusal()}
  end

  defp jira_allowed(_kind, _profile, _scope, _harness), do: :ok

  defp jira_profile?(:work_system, {:agent, :work}, _harness), do: true

  defp jira_profile?(profile, scope, harness) when is_binary(profile) do
    case profile_domain(harness, profile) do
      :work ->
        true

      :personal ->
        false

      nil ->
        profile == "default" and scope == {:agent, :work} and
          Ontic.Runtime.Profiles.profileless?()
    end
  end

  defp jira_profile?(_profile, _scope, _harness), do: false

  defp profile_domain(harness, profile) when not is_nil(harness) do
    Domains.mapped_domain(Domains.snapshot(nil), {harness, profile})
  end

  defp profile_domain(nil, profile) do
    domains =
      for {{_h, p}, domain} <- Domains.snapshot(nil).profiles,
          p == profile,
          do: domain

    cond do
      :work in domains -> :work
      :personal in domains -> :personal
      true -> nil
    end
  end

  defp fetch_text("slack_thread", l, _scope),
    do: with_args(l, ["channel"], fn c -> Fetch.slack_thread(c, l["thread_ts"] || l["ts"]) end)

  defp fetch_text("slack", l, _scope) do
    with_args(l, ["channel", "ts"], fn c ->
      if l["thread"] in [true, "true"],
        do: Fetch.slack_thread(c, l["ts"]),
        else: Fetch.slack_message(c, l["ts"], l["thread_ts"])
    end)
  end

  defp fetch_text("jira", l, _scope), do: with_args(l, ["key"], &Fetch.jira_issue/1)

  defp fetch_text("bw", l, scope) do
    with_args(l, ["board", "id"], fn board ->
      with :ok <- Bw.allow_path(board, scope),
           true <- Bw.Identity.matches?(l, board),
           {:ok, ticket} <- Bw.show({:system, :sources}, board, l["id"], scope: scope) do
        {:ok, Jason.encode!(ticket, pretty: true)}
      else
        false -> {:error, "The citation belongs to another board or instance."}
        {:error, why} when is_binary(why) -> {:error, why}
        {:error, why} -> {:error, inspect(why)}
      end
    end)
  end

  defp fetch_text("upload", l, scope) do
    with_args(l, ["upload"], fn id ->
      case Uploads.for_source(%Source{kind: :upload, locator: %{"upload_id" => id}}) do
        %{project_id: project_id} = upload ->
          if visible?(project_id, scope),
            do: read_file(upload.path),
            else: {:error, "No upload has the id #{id}."}

        nil ->
          {:error, "No upload has the id #{id}."}
      end
    end)
  end

  defp fetch_text("artifacts", l, scope), do: with_args(l, ["path"], &read_artifact(&1, scope))
  defp fetch_text(kind, _l, _scope), do: {:error, "sources.read cannot read a #{kind} source."}

  # Whether `scope` sees a project: a work session sees work projects only,
  # and a row with no project counts as personal.
  defp visible?(nil, {:agent, :work}), do: false
  defp visible?(nil, _scope), do: true
  defp visible?(project_id, scope), do: Projects.get(project_id, as: scope) != nil

  # A file the backfill's Artifacts job could read: an artifact type at or
  # under an approved artifacts location the scope sees.
  defp read_artifact(path, scope) do
    path = Path.expand(path)

    cond do
      not Fetch.artifact?(path) ->
        {:error, "sources.read reads only .md, .txt and .vtt files."}

      not listed_artifact?(path, scope) ->
        {:error, "#{path} is under no approved artifact location this session can read."}

      true ->
        read_file(path)
    end
  end

  defp listed_artifact?(path, scope) do
    from(l in List, where: l.status == :approved, select: {l.project_id, l.sources})
    |> Repo.all()
    |> Enum.any?(fn {project_id, sources} ->
      visible?(project_id, scope) and
        Enum.any?(sources, &(&1["kind"] == "artifacts" and under?(path, &1["name"])))
    end)
  end

  defp under?(path, location) do
    location = location |> Path.expand() |> String.trim_trailing("/")
    path == location or String.starts_with?(path, location <> "/")
  end

  defp with_args(locator, keys, fun) do
    locator = alias_keys(locator)

    case Enum.reject(keys, &present?(locator[&1])) do
      [] -> fun.(locator[hd(keys)])
      missing -> {:error, "Name the source's #{Enum.join(missing, " and ")}."}
    end
  end

  # The locator names agents use for the same thing.
  defp alias_keys(locator) do
    locator
    |> rename("channel_id", "channel")
    |> rename("issue", "key")
    |> rename("ticket", "id")
    |> rename("upload_id", "upload")
  end

  defp rename(map, from, to) do
    case Map.pop(map, from) do
      {nil, map} -> map
      {value, map} -> Map.put_new(map, to, value)
    end
  end

  # Uploads and artifact paths, the vault's among them, so through
  # Ontic.Ops.Disk: a read macOS holds or refuses answers with why, not a
  # hang or a missing file.
  @doc "Whether `read/3` gives an agent the file's text: a PDF, an image and a .docx have none it reads."
  @spec readable?(Path.t()) :: boolean()
  def readable?(path), do: match?({:ok, _text}, read_file(path))

  defp read_file(path) do
    if String.downcase(Path.extname(path)) == ".docx",
      do: {:error, "sources.read cannot read .docx files yet."},
      else: read_regular(path)
  end

  defp read_regular(path) do
    case Disk.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        path |> Disk.head(@read_bytes) |> read_result(path, size)

      {:ok, %File.Stat{}} ->
        {:error, "No file at #{path}."}

      {:error, :enoent} ->
        {:error, {:not_found, "No file at #{path}."}}

      {:error, _why} = error ->
        read_result(error, path, 0)
    end
  end

  # A longer file gives its start, whole characters only, and that there is more.
  defp read_result({:ok, bytes}, path, size) do
    more? = size > byte_size(bytes)
    text = if more?, do: whole_characters(bytes), else: bytes

    cond do
      not String.valid?(text) or String.contains?(text, <<0>>) ->
        {:error, "#{Path.basename(path)} is not a text file, so Ontic cannot read it."}

      more? ->
        {:ok, {text, true}}

      true ->
        {:ok, text}
    end
  end

  defp read_result({:error, why}, path, _size),
    do: {:error, "Could not read #{path}: #{Disk.format_error(why)}."}

  defp whole_characters(text) do
    0..min(3, byte_size(text))
    |> Enum.map(&binary_part(text, 0, byte_size(text) - &1))
    |> Enum.find(text, &String.valid?/1)
  end

  ## Search

  @search_channels 10
  @search_matches 40

  @doc """
  Searches the Slack channels on the project's approved source list for
  `query`, live through Slack's own search, and stores nothing. Options:

    * `:channel` - the id of one listed channel to search alone.
    * `:before`, `:after` - ISO dates.

  Each channel is one search, in list order, and one with no match is read
  once to tell it from a channel Slack does not know. Matches are taken in
  turn, each in Slack's order, #{@search_matches} at most, so one busy
  channel does not crowd out the rest. A list with more than
  #{@search_channels} channels needs `:channel`. The query's own `in:`
  terms are dropped, and a match counts only when its permalink names the
  channel searched (`Ontic.Sources.Fetch.slack_search/3`).

  Returns `{:ok, %{matches:, total:, failed:}}`. `failed` names each
  channel not searched and why. A rate limit stops the search there and
  keeps what it found.
  """
  @spec search(Project.t(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def search(%Project{} = project, query, opts \\ []) do
    with {:ok, query} <- search_query(query),
         :ok <- search_date("before", opts[:before]),
         :ok <- search_date("after", opts[:after]),
         {:ok, channels, unsearchable} <- search_channels(project, opts[:channel]) do
      {found, failed} = search_each(channels, query, Keyword.take(opts, [:before, :after]))

      {:ok,
       %{
         matches: found |> Enum.map(&elem(&1, 0)) |> take_in_turn(),
         total: found |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
         failed: unsearchable ++ failed
       }}
    end
  end

  # The query without its own channel filters: in:#name, in:<#ID>,
  # in:"a name", and the same with a minus.
  defp search_query(query) do
    ~r/(?<!\S)-?in:(?:"[^"]*"|<[^>]*>|\S*)/i
    |> Regex.replace(query, " ")
    |> String.split()
    |> case do
      [] -> {:error, "Name words to search for. Pick a channel with channel, not in:."}
      words -> {:ok, Enum.join(words, " ")}
    end
  end

  defp search_date(_key, nil), do: :ok

  defp search_date(key, date) do
    case Date.from_iso8601(date) do
      {:ok, _date} -> :ok
      {:error, _why} -> {:error, "#{key} must be a date, such as 2026-12-04."}
    end
  end

  defp search_channels(project, only) do
    list = approved_list(project)
    slack = if list, do: Enum.filter(list.sources, &(&1["kind"] == "slack")), else: []
    {listed, nameless} = Enum.split_with(slack, &searchable_id/1)
    channels = Enum.uniq_by(listed, &searchable_id/1)

    cond do
      slack == [] ->
        {:error, "#{project.name} has no Slack channel on an approved source list."}

      only != nil ->
        case Enum.find(channels, &(searchable_id(&1) == only)) do
          nil -> {:error, "#{only} is not an approved channel. #{channel_choices(channels)}"}
          channel -> {:ok, [channel], []}
        end

      length(channels) > @search_channels ->
        {:error,
         "The list has #{length(channels)} Slack channels, too many for one search. #{channel_choices(channels)}"}

      true ->
        reason = "The list has no channel id for it, so it cannot be searched."
        {:ok, channels, Enum.map(nameless, &%{source: &1["name"], reason: reason})}
    end
  end

  # The id a search filters by. An entry with no id can hold it as its name.
  defp searchable_id(entry) do
    Enum.find(
      [entry["id"], entry["name"]],
      &(is_binary(&1) and &1 =~ ~r/\A[CDG](?=[A-Z0-9]*\d)[A-Z0-9]{8,}\z/)
    )
  end

  defp channel_choices([]), do: "No listed channel has an id."

  defp channel_choices(channels) do
    "Set channel to one of: " <>
      Enum.map_join(channels, ", ", &"#{searchable_id(&1)} (#{&1["name"]})") <> "."
  end

  @search_slowed "Slack asked Ontic to slow down. Search again in a minute."

  defp search_each(channels, query, opts) do
    {found, failed, _limited?} =
      Enum.reduce(channels, {[], [], false}, fn channel, {found, failed, limited?} ->
        id = searchable_id(channel)

        case if(limited?, do: :limited, else: Fetch.slack_search(id, query, opts)) do
          {:ok, rows, total} ->
            rows = Enum.map(rows, &Map.merge(&1, %{channel: id, title: slack_title(channel)}))
            {[{rows, total} | found], failed, false}

          {:error, why} when is_binary(why) ->
            {found, [%{source: channel["name"], reason: why} | failed], false}

          _limited ->
            {found, [%{source: channel["name"], reason: @search_slowed} | failed], true}
        end
      end)

    {Enum.reverse(found), Enum.reverse(failed)}
  end

  # Every channel's first match, then every channel's second, and so on.
  defp take_in_turn(channels) do
    channels
    |> Enum.flat_map(&Enum.with_index/1)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.take(@search_matches)
    |> Enum.map(&elem(&1, 0))
  end

  ## Refresh

  @thread_days 14
  @threads_per_channel 50

  @doc """
  Adds a sources row for each item newer than its source's mark, for every
  source on the project's approved list (or the kinds in `:kinds`), and
  moves the marks, in one change by `:actor`. Slack threads count too: a
  parent under #{@thread_days} days old whose reply count changed since the
  last look has its new replies added, and so does a thread with a mark
  under #{@thread_days} days old whose parent the read did not reach,
  #{@threads_per_channel} threads per channel at most. Each author is
  observed once per refresh.

  Options: `:actor` (required); `:kinds`; `:profile`, the calling session's
  (Jira is refreshed only for a Jira-enabled one); `:scope`, the bw read
  scope, the actor's by default; `:now`.

  Returns `{:ok, %{added: sources, refused: [...], failed: [...],
  rate_limited: boolean}}`. Once Slack refuses for its rate limit, the
  remaining Slack sources wait for the next look and read as failed. A
  screen cut short twice adds nothing, moves no mark and answers
  `{:error, {:screen_unfinished, fields, why}}`.
  """
  @spec refresh(Project.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def refresh(%Project{} = project, opts) do
    actor = Keyword.fetch!(opts, :actor)
    kinds = opts[:kinds]

    case approved_list(project) do
      nil ->
        {:error, "#{project.name} has no approved source list to refresh."}

      list ->
        # A list approved before the scheduled refresh existed, or a chain
        # lost to a wiped queue, starts again on the first refresh.
        Ontic.Jobs.SourceRefresh.ensure()
        scope = Keyword.get_lazy(opts, :scope, fn -> Bw.scope(actor) end)
        listed = Enum.filter(list.sources, &(kinds == nil or &1["kind"] in kinds))

        {private, visible} =
          Enum.split_with(listed, fn source ->
            source["kind"] == "bw" and Bw.allow_path(source["name"], scope) != :ok
          end)

        jira_allowed? = jira_profile?(opts[:profile], scope, opts[:harness])
        {jira, rest} = Enum.split_with(visible, &(&1["kind"] == "jira" and not jira_allowed?))

        if rest == [] and jira != [] and private == [] do
          {:error, Ontic.Identity.jira_refusal()}
        else
          refused = Enum.map(jira, & &1["name"])
          refused = if private == [], do: refused, else: ["Personal boards" | refused]
          now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
          do_refresh(actor, project, rest, refused, {scope, now})
        end
    end
  end

  @slowed "Slack asked Ontic to slow down. The next look waits longer."

  defp do_refresh(actor, project, sources, refused, {scope, now}) do
    marks = marks(project)
    rows = mark_rows(project)

    {found, failed, limited?} =
      Enum.reduce(sources, {[], [], false}, fn source, {found, failed, limited?} ->
        if limited? and source["kind"] == "slack" do
          {found, [%{source: source["name"], reason: @slowed} | failed], true}
        else
          case fetch_since(source, {marks, rows}, scope, now) do
            {:ok, entries} ->
              {entries ++ found, failed, limited?}

            {:limited, entries, why} ->
              {entries ++ found, [%{source: source["name"], reason: why} | failed], true}

            {:error, why} ->
              {found, [%{source: source["name"], reason: why} | failed], limited?}
          end
        end
      end)

    with {:ok, added} <- add_found(actor, project, Enum.reverse(found)) do
      {:ok,
       %{added: added, refused: refused, failed: Enum.reverse(failed), rate_limited: limited?}}
    end
  end

  # Each entry: the listed source, the mark key, its new items and the mark
  # (with a thread's reply count) that covers them.
  defp add_found(_actor, _project, []), do: {:ok, []}

  defp add_found(actor, project, entries) do
    {starts, entries} = Enum.split_with(entries, &(&1[:start?] == true))
    start_marks!(project, Map.new(starts, &{&1.key, {&1.mark, &1.count}}))
    marks = Map.new(entries, &{&1.key, {&1.mark, &1[:count]}})

    if Enum.all?(entries, &(&1.items == [])) do
      # Only thread counts moved: no sources row, so no change either.
      put_marks!(project, marks)
      {:ok, []}
    else
      actor
      |> Ledger.transact("Refreshed the sources of #{project.name}", fn _change ->
        accounts =
          People.observe_all!(for e <- entries, i <- e.items, s = sighting(e.source, i), do: s)

        added =
          for %{source: source, items: items} <- entries, item <- items do
            account = accounts[author_key(source, item)]

            insert_source!(
              project,
              source,
              Map.put(item, :author_account_id, account && account.id)
            )
          end

        put_marks!(project, marks)
        {:ok, Enum.reject(added, &is_nil/1)}
      end)
      |> case do
        {:ok, {_change, added}} -> {:ok, added}
        {:error, _reason} = error -> error
      end
    end
  end

  defp sighting(source, %{at: %DateTime{} = at} = item) do
    case author_key(source, item) do
      {system, raw} -> {system, raw, at}
      nil -> nil
    end
  end

  defp sighting(_source, _item), do: nil

  defp author_key(%{"kind" => kind}, item), do: People.author_key(kind, item[:author])

  defp fetch_since(%{"kind" => "slack"} = s, {marks, rows}, _scope, now) do
    channel = s["id"] || s["name"]
    key = mark_key(s)

    case slack_entries(channel, marks[key], thread_rows(rows, channel), now: now) do
      {:ok, read} ->
        {top, replies} = Enum.split_with(read.items, &is_nil(&1.locator["thread_ts"]))
        by_thread = Enum.group_by(replies, & &1.locator["thread_ts"])

        channel_entry =
          if top == [],
            do: [],
            else: [%{source: s, key: key, items: top, mark: read.channel_mark}]

        threads =
          read.thread_marks
          |> Enum.sort_by(fn {ts, _} -> Fetch.ts_number(ts) end)
          |> Enum.map(fn {ts, {mark, count}} ->
            %{
              source: s,
              key: thread_key(channel, ts),
              items: Map.get(by_thread, ts, []),
              mark: mark,
              count: count,
              start?: mark == ts and count == 0
            }
          end)

        if read.rate_limited?,
          do: {:limited, channel_entry ++ threads, @slowed},
          else: {:ok, channel_entry ++ threads}

      {:error, {:rate_limited, why}} ->
        {:limited, [], why}

      {:error, _why} = error ->
        error
    end
  end

  defp fetch_since(%{"kind" => "jira"} = s, {marks, _rows}, _scope, _now),
    do: s["name"] |> Fetch.jira(since: iso(marks[mark_key(s)])) |> entries(s)

  defp fetch_since(%{"kind" => "bw"} = s, {marks, _rows}, scope, _now),
    do: s["name"] |> Fetch.bw(since: iso(marks[mark_key(s)]), scope: scope) |> entries(s)

  defp fetch_since(%{"kind" => "artifacts"} = s, {marks, _rows}, _scope, _now),
    do: s["name"] |> Fetch.artifacts(since: iso(marks[mark_key(s)])) |> entries(s)

  defp entries({:ok, []}, _source), do: {:ok, []}

  defp entries({:ok, items}, source),
    do: {:ok, [%{source: source, key: mark_key(source), items: items, mark: mark(source, items)}]}

  defp entries({:error, _why} = error, _source), do: error

  @doc """
  Reads Slack channel `channel` past its marks, thread replies included:
  the messages newer than `mark` (a Slack ts, or nil for the newest
  ones) and the new replies of each thread worth a read. `threads` holds
  what was read of each thread so far, parent ts to `{mark, reply count}`.
  A thread is worth a read when its parent is under #{@thread_days} days
  old and either this read saw it with another reply count than `threads`
  holds, or `threads` follows it and this read did not reach its parent,
  so a thread stays followed after its parent scrolls back past the pages
  a read takes. #{@threads_per_channel} threads at most: those with replies
  not read yet first (a changed reply count or a starting mark), then the
  rest, newest parent first within each. Option `:now`.

  Answers `{:ok, %{items:, channel_mark:, thread_marks:, rate_limited?:}}`:
  the messages and replies read (a reply's locator holds its `thread_ts`),
  the newest top-level ts (nil when no message is new), and each thread
  read, parent ts to its new `{mark, reply count}`. A reply never moves
  the channel mark. Every thread worth a read that has no mark in
  `threads` and was not read, past the #{@threads_per_channel} thread cap
  or kept back by Slack, gets the starting mark `{parent ts, 0}`, so the
  next read follows it once the channel mark has moved past its parent;
  a caller writes those with `start_marks!/2`. Once Slack refuses for its
  rate limit part way through the threads, the replies read so far stay,
  a thread not read keeps its mark, and `rate_limited?` is true. A refused
  history read answers `{:error, {:rate_limited, why}}`.
  """
  @spec slack_entries(String.t(), String.t() | nil, map(), keyword()) ::
          {:ok,
           %{
             items: [Fetch.item()],
             channel_mark: String.t() | nil,
             thread_marks: %{String.t() => {String.t(), non_neg_integer()}},
             rate_limited?: boolean()
           }}
          | {:error, String.t() | {:rate_limited, String.t()}}
  def slack_entries(channel, mark, threads, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, items, parents} <- Fetch.slack_since(channel, mark, now) do
      {replies, thread_marks, limited?} = read_threads(channel, parents, threads, now)

      {:ok,
       %{
         items: items ++ replies,
         channel_mark: if(items != [], do: mark(%{"kind" => "slack"}, items)),
         thread_marks: thread_marks,
         rate_limited?: limited?
       }}
    end
  end

  @doc "The Slack thread marks of a project's channel, parent ts to `{mark, reply count}`."
  @spec slack_threads(Project.t(), String.t()) :: %{
          String.t() => {String.t(), non_neg_integer() | nil}
        }
  def slack_threads(%Project{} = project, channel),
    do: project |> mark_rows() |> thread_rows(channel)

  defp thread_rows(rows, channel) do
    prefix = thread_key(channel, "")
    for {^prefix <> ts, value} <- rows, into: %{}, do: {ts, value}
  end

  defp read_threads(channel, parents, threads, now) do
    cutoff = DateTime.add(now, -@thread_days * 86_400, :second)
    seen = MapSet.new(parents, & &1.ts)

    changed =
      Enum.reject(parents, fn %{ts: ts, replies: n} -> match?({_mark, ^n}, threads[ts]) end)

    followed = for {ts, _mark} <- threads, ts not in seen, do: %{ts: ts, replies: nil}

    # Threads with replies not read yet (a changed count, a start or no
    # mark) go first, so a thread past the cap is read on the next pass
    # instead of losing its place to threads already read.
    recent =
      (changed ++ followed)
      |> Enum.filter(&recent?(&1.ts, cutoff))
      |> Enum.sort_by(&{unread?(&1, threads), Fetch.ts_number(&1.ts)}, :desc)

    {items, marks, limited?} =
      read_replies(channel, Enum.take(recent, @threads_per_channel), threads)

    # A thread seen for the first time that this read did not get to, past
    # the cap or kept back by the rate limit, starts at its parent with no
    # replies read, so the next read follows it even once the channel mark
    # has moved past its parent. A thread read here takes its own mark.
    starts = for %{ts: ts} <- recent, threads[ts] == nil, into: %{}, do: {ts, {ts, 0}}

    {items, Map.merge(starts, marks), limited?}
  end

  defp unread?(%{replies: nil, ts: ts}, threads), do: match?({^ts, 0}, threads[ts])
  defp unread?(_changed, _threads), do: true

  defp read_replies(channel, worth, threads) do
    Enum.reduce_while(worth, {[], %{}, false}, fn %{ts: ts}, {items, marks, false} ->
      {mark, _count} = threads[ts] || {nil, nil}

      case Fetch.slack_replies(channel, ts, mark) do
        {:ok, new, replies} ->
          mark = if new == [], do: mark || ts, else: mark(%{"kind" => "slack"}, new)
          {:cont, {items ++ new, Map.put(marks, ts, {mark, replies}), false}}

        {:error, {:rate_limited, _why}} ->
          {:halt, {items, marks, true}}

        {:error, why} ->
          Logger.info("Ontic.Sources: thread #{ts} in #{channel} not read: #{inspect(why)}")
          {:cont, {items, marks, false}}
      end
    end)
  end

  defp recent?(ts, cutoff) do
    case Fetch.ts_time(ts) do
      %DateTime{} = at -> DateTime.compare(at, cutoff) == :gt
      nil -> false
    end
  end

  @doc """
  The later of two marks of `source`, by Slack ts or by time: a refresh
  that moved a mark past what a backfill chunk read keeps it. A nil mark
  gives way to the other.
  """
  @spec newer_mark(map(), String.t() | nil, String.t()) :: String.t()
  def newer_mark(_source, nil, mark), do: mark

  def newer_mark(%{"kind" => "slack"}, old, mark),
    do: if(Fetch.ts_number(old) > Fetch.ts_number(mark), do: old, else: mark)

  def newer_mark(_source, old, mark) do
    case {iso(old), iso(mark)} do
      {%DateTime{} = a, %DateTime{} = b} -> if DateTime.after?(a, b), do: old, else: mark
      _ -> mark
    end
  end

  @doc "The mark that covers `items` of a source: the newest Slack ts or item time."
  @spec mark(map(), [map()]) :: String.t()
  def mark(%{"kind" => "slack"}, items),
    do: items |> Enum.map(& &1.id) |> Enum.max_by(&Fetch.ts_number/1)

  def mark(_source, items) do
    items
    |> Enum.map(& &1.at)
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> DateTime.utc_now() end)
    |> DateTime.to_iso8601()
  end

  defp iso(mark), do: Ontic.Backfill.Records.parse_time(mark)

  # A new sources row for an item, titled with its listed channel's name
  # when it is a Slack message, or nil when one with its kind and locator
  # exists.
  defp insert_source!(project, source, item) do
    kind = item_kind(source["kind"])
    key = Source.locator_key(item.locator)

    {n, rows} =
      Repo.insert_all(
        Source,
        [
          %{
            id: Ecto.UUID.generate(version: 7),
            kind: kind,
            locator: item.locator,
            locator_key: key,
            observed_at: item.at,
            author_account_id: item.author_account_id,
            title: slack_title(source),
            project_id: project.id,
            inserted_at: DateTime.utc_now(),
            updated_at: DateTime.utc_now()
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:kind, :locator_key],
        returning: true
      )

    if n == 1, do: hd(rows)
  end

  defp item_kind("slack"), do: :slack_message
  defp item_kind("jira"), do: :jira_issue
  defp item_kind("bw"), do: :bw_ticket
  defp item_kind("artifacts"), do: :artifact

  defp owner_only(:owner), do: :ok
  defp owner_only({:owner, _id}), do: :ok
  defp owner_only(_actor), do: {:error, :owner_only}

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
