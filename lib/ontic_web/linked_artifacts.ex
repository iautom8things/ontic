defmodule OnticWeb.LinkedArtifacts do
  @moduledoc """
  The artifacts of linked machines on /artifacts, both ends of them
  (ontic.artifacts.linked_library).

  The machine that has them answers a page (`page_json/2`), one of them with what it shows
  (`item_json/3`) and an image's bytes (`image/2`), always out of what `seen/1` leaves for
  what the link may read. The machine the owner looks from asks (`read/3`, `open/2`) and gets
  rows and previews as `Ontic.Artifacts` answers them for its own, with the machine's name as
  `instance` and in the key.
  """

  alias Ontic.{Artifacts, Instances, Projects}
  alias Ontic.Artifacts.Thumbs
  alias Ontic.Fleet.{Remote, Shown}
  alias Ontic.Projects.Shared
  alias OnticWeb.Components.Marks
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Remote, as: Page
  alias OnticWeb.ThreadLive.{RemoteArtifacts, Thread}

  @page_rows 48
  @wait_ms 2_500
  # A project's list has no Show more over the link.
  @most_pages 20
  @filters ~w(q kind source project agent)a

  @type domain :: :work | :personal

  @typedoc """
  The domains a link serves, or `{:opened, domain}` for one with a single domain that also gets all
  of the projects the owner opened to it (`OnticWeb.Peer.Scope.wide_reach/1`).
  """
  @type reach :: [domain()] | {:opened, domain()}
  @type page :: %{rows: [Artifacts.row()], next_cursor: String.t() | nil}

  ## The machine that answers

  @doc """
  A page of what agents made here, as a link that reads by `reach` may see it, with no count of the
  rest. What is of opened projects goes along for a machine that asks with `shared=1`.
  """
  @spec page_json(map(), reach()) :: map()
  def page_json(params, reach) do
    filters = for key <- @filters, "" <> _ = text <- [params[to_string(key)]], do: {key, text}
    opts = [limit: limit(params["limit"]), cursor: cursor(params["cursor"])] ++ filters

    case seen(asked(params, reach)) do
      nil ->
        %{"rows" => [], "next" => nil}

      seen ->
        page = Artifacts.library(opts ++ seen)

        %{
          "rows" => Enum.map(page.rows, &row_json(&1, reach)),
          "next" => sent_cursor(page.next_cursor)
        }
    end
  end

  @doc "The artifact `key` and what it shows, or nil when the link may not see it or it is gone."
  @spec item_json(String.t(), map(), reach()) :: map() | nil
  def item_json(key, params, reach) do
    if row = item(key, asked(params, reach)) do
      shows =
        case RemoteArtifacts.preview_json(row) do
          {:ok, preview} -> %{"preview" => preview}
          {:error, words} -> %{"failed" => words}
        end

      Map.put(shows, "row", row_json(row, reach))
    end
  end

  @doc "The image the artifact `key` is, for a link that may see it."
  @spec image(String.t(), reach()) :: {:ok, map()} | {:error, :not_found}
  def image(key, reach) do
    with "n-" <> id <- key, %{} <- item(key, reach, versions: false) do
      Artifacts.read_image(id)
    else
      _none -> {:error, :not_found}
    end
  end

  @doc """
  The picture of an artifact's tile, for a link that may see it: its file, or the image itself
  when it is small. One that is not drawn yet is queued and not found.
  """
  @spec thumb(String.t(), Thumbs.theme(), reach()) ::
          {:ok, Path.t() | map()} | {:error, :not_found}
  def thumb(key, theme, reach) do
    with "n-" <> id <- key, %{} = row <- item(key, reach, versions: false) do
      case Thumbs.find([row], theme, &Thread.stored_call/2)[Thumbs.stamp(row)] do
        nil -> {:error, :not_found}
        :original -> Artifacts.read_image(id)
        version -> Thumbs.locate(id, theme, version)
      end
    else
      _none -> {:error, :not_found}
    end
  end

  # `Ontic.Artifacts.get/2` reads whatever the focus hides, so it is never asked here.
  defp item(key, asked, opts \\ [])

  defp item("n-" <> id, asked, opts) do
    if seen = seen(asked) do
      ([id: id, limit: 1] ++ opts ++ seen)
      |> Artifacts.library()
      |> Map.fetch!(:rows)
      |> List.first()
    end
  end

  defp item("p-" <> _ = ref, asked, opts) do
    if key = Artifacts.node_key(ref), do: item(key, asked, opts)
  end

  defp item(_key, _asked, _opts), do: nil

  # What `Ontic.Artifacts.library/1` may answer for the domains a link serves. One domain asks
  # `Scope` for each artifact. A machine with none known sees nothing. `{:opened_alone, only}` is
  # what is of opened projects without the link's own.
  defp seen({:opened, only} = reach),
    do: [focus: opened(only), keep: &Scope.artifacts(&1, reach)]

  defp seen({:opened_alone, only}),
    do: [
      focus: opened(only),
      keep: &(Scope.artifacts(&1, {:opened, only}) -- Scope.artifacts(&1, only))
    ]

  defp seen(domains) do
    case Enum.uniq(domains) do
      [] -> nil
      [domain] -> [focus: {:domain, domain}, keep: &Scope.artifacts(&1, domain)]
      _both -> [focus: :all, keep: & &1]
    end
  end

  defp opened(only), do: {:opened, only, Map.keys(Shared.with_link(only).projects)}

  # The other machine may ask for less than its link serves. An older one cannot read a row of an
  # opened project, so it asks for none.
  defp asked(%{"shared" => "1"} = params, {:opened, only} = reach) do
    case params["domain"] do
      nil -> reach
      domain -> if domain == to_string(only), do: reach, else: {:opened_alone, only}
    end
  end

  defp asked(params, {:opened, only}), do: asked(params, [only])

  defp asked(params, domains) do
    case params["domain"] do
      nil -> domains
      domain -> Enum.filter(domains, &(to_string(&1) == domain))
    end
  end

  defp limit(text) do
    case is_binary(text) && Integer.parse(text) do
      {n, ""} when n in 1..@page_rows -> n
      _other -> @page_rows
    end
  end

  defp sent_cursor(nil), do: nil

  defp sent_cursor({at, name, domain}),
    do: [at, name, domain] |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp cursor(text) when is_binary(text) do
    with {:ok, json} <- Base.url_decode64(text, padding: false),
         {:ok, [at, name, domain]} when is_binary(at) and is_binary(name) <- Jason.decode(json),
         %{^domain => known} <- %{"work" => :work, "personal" => :personal} do
      {at, name, known}
    else
      _unreadable -> nil
    end
  end

  defp cursor(_none), do: nil

  # A thread that `Ontic.Artifacts` may not name is left out of the row there.
  defp row_json(row, reach) do
    thread = row.thread

    # What its tile says there until it has a picture.
    row = if row[:summary], do: row, else: Map.put(row, :summary, Thumbs.words(row))

    row
    |> RemoteArtifacts.row_json(thread && thread.slug, thread && thread.project_id)
    |> Map.put(:thread, thread && thread_json(thread, row))
    |> Map.put(:pictured, Thumbs.stamp(row) != nil)
    |> shared_json(reach)
  end

  # A row of the other domain is of an opened project, or the link would not see it.
  defp shared_json(%{domain: domain} = json, {:opened, only}) when domain not in [nil, only],
    do: Map.put(json, :shared, true)

  defp shared_json(json, _reach), do: json

  # The mark of its agent, so the tile there looks as the thread does in the sidebar.
  defp thread_json(thread, row) do
    pick = with %{shape: shape, hue: hue} <- thread.mark, do: %{shape: shape, hue: hue}

    thread
    |> Map.take([:path, :name, :harness])
    |> Map.put(:mark, if(is_map(pick), do: pick))
    |> Map.merge(Map.take(row, [:session_id, :turn_seq]))
    |> Map.merge(archived_json(thread))
  end

  # A question about it starts a new thread there, in the same project.
  defp archived_json(%{archived: true, project_id: id}) do
    project = id && Projects.get(id, as: :owner)
    %{archived: true, project: if(project && project.archived_at == nil, do: project.slug)}
  end

  defp archived_json(_thread), do: %{}

  ## The machine the owner looks from

  @doc """
  The linked machines whose artifacts belong on the page under `focus`, each with nil when it can
  be asked now, else why its artifacts are not here.
  """
  @spec machines(Artifacts.focus()) :: [{String.t(), String.t() | nil}]
  def machines(focus) do
    for peer <- Shown.list(),
        peer.enabled or Instances.connects?(peer),
        shows?(peer.allowed_domains, focus) or shares?(peer, focus),
        do: {peer.name, silent(peer)}
  end

  # A space is this machine's own.
  defp shows?(domains, :all), do: domains != []
  defp shows?(domains, {:domain, domain}), do: domain in domains
  defp shows?(_domains, {:space, _id}), do: false

  # A machine that opened a whole project of the other domain to this one has its artifacts too.
  defp shares?(%{name: name, allowed_domains: [only]}, {:domain, domain}) when domain != only,
    do: Remote.shares_whole?(name)

  defp shares?(_peer, _focus), do: false

  defp silent(%{enabled: false, name: name}),
    do: "This machine cannot connect to #{name}, so its artifacts are not shown."

  defp silent(%{status: :online} = peer) do
    if Ontic.Fleet.Protocol.too_old?(peer), do: older(peer.name)
  end

  defp silent(%{name: name}), do: away(name)

  defp older(name), do: "#{name} runs an older Ontic, so its artifacts are not shown."
  defp away(name), do: "#{name} is out of reach, so its artifacts are not shown."

  @doc """
  The linked machines that have `project` too and whose link serves its domain or opened the
  project, as `machines/1` tells them.
  """
  @spec places(Projects.Project.t()) :: [{String.t(), String.t() | nil}]
  def places(project) do
    names = for {name, _slug} <- Remote.places(project), do: name
    Enum.filter(machines({:domain, project.domain}), fn {name, _why} -> name in names end)
  end

  @doc "All that agents on the machine `name` made for `project`, whatever its slug there."
  @spec of_project(String.t(), Projects.Project.t()) ::
          {:ok, [Artifacts.row()]} | {:error, String.t()}
  def of_project(name, project) do
    slugs = for {^name, slug} <- Remote.places(project), do: slug

    Enum.reduce_while(slugs, {:ok, []}, fn slug, {:ok, rows} ->
      case all(name, [project: slug], {:domain, project.domain}, @most_pages) do
        {:ok, more} -> {:cont, {:ok, rows ++ more}}
        {:error, words} -> {:halt, {:error, words}}
      end
    end)
  end

  @doc """
  How many artifacts the machine `name` has for `project` by the first page alone, and whether
  more follow.
  """
  @spec count_of_project(String.t(), Projects.Project.t()) :: {non_neg_integer(), boolean()}
  def count_of_project(name, project) do
    for {^name, slug} <- Remote.places(project),
        {:ok, page} <- [read(name, {:domain, project.domain}, project: slug)],
        reduce: {0, false} do
      {count, more?} -> {count + length(page.rows), more? or page.next_cursor != nil}
    end
  end

  defp all(name, opts, focus, pages) do
    with {:ok, %{rows: rows, next_cursor: next}} <- read(name, focus, opts) do
      if next && pages > 1 do
        with {:ok, more} <- all(name, Keyword.put(opts, :cursor, next), focus, pages - 1),
             do: {:ok, rows ++ more}
      else
        {:ok, rows}
      end
    end
  end

  @doc "A page of what agents on the machine `name` made, or why there is none."
  @spec read(String.t(), Artifacts.focus(), keyword()) :: {:ok, page()} | {:error, String.t()}
  def read(name, focus, opts) do
    params =
      opts |> Keyword.take([:cursor | @filters]) |> Enum.reject(&(elem(&1, 1) in [nil, ""]))

    with %{allowed_domains: allowed} <- Shown.get(name),
         domains = narrowed(allowed, focus),
         {:ok, %{"rows" => rows} = json} when is_list(rows) <-
           Remote.list_library(name, params ++ asks(allowed, focus), @wait_ms) do
      rows = Enum.flat_map(rows, &List.wrap(row(&1, name, domains)))
      next = json["next"]
      {:ok, %{rows: rows, next_cursor: if(is_binary(next) and rows != [], do: next)}}
    else
      {:ok, _unreadable} ->
        {:error, "#{name} answered in a way Ontic could not read."}

      {:error, :timeout} ->
        {:error, "#{name} did not answer in time, so its artifacts are not shown."}

      {:error, :updating} ->
        {:error, older(name)}

      {:error, {:refused, words}} ->
        {:error, "#{name}: #{words}"}

      _offline ->
        {:error, away(name)}
    end
  end

  @doc """
  `was`, the pages of a machine that are loaded, with its first page read again as `fresh`.
  Older rows that are loaded stay below it, and so does the place where Show more goes on.
  """
  @spec again(map(), page()) :: map()
  def again(was, %{next_cursor: nil} = fresh), do: Map.merge(was, fresh)

  def again(was, %{rows: rows} = fresh) do
    known = MapSet.new(rows ++ Enum.flat_map(rows, &(&1[:versions] || [])), & &1.key)
    last = List.last(rows).at

    case Enum.reject(was.rows, &(&1.key in known or DateTime.compare(&1.at, last) == :gt)) do
      [] -> Map.merge(was, fresh)
      older -> %{was | rows: rows ++ older}
    end
  end

  @doc "Reads one artifact by the key `read/3` gave its row: the row and what it shows."
  @spec open(String.t()) ::
          {:ok, Artifacts.row(), {:ok, map()} | {:error, String.t()}} | {:error, String.t()} | nil
  def open(key) do
    with {name, sent} <- split(key), %{allowed_domains: domains} <- Shown.get(name) do
      with {:ok, json} <- Remote.read_library(name, sent, asks(domains, :all)),
           %{} = row <- row(json["row"], name, domains) do
        {:ok, row, shown(json, row)}
      else
        {:error, :not_found} -> nil
        {:error, reason} -> {:error, Page.act_words(reason, name)}
        nil -> nil
      end
    else
      _none -> nil
    end
  end

  defp shown(%{"failed" => words}, _row) when is_binary(words), do: {:error, words}

  defp shown(json, row) do
    {name, sent} = split(row.key)
    segment = &URI.encode(&1, fn char -> URI.char_unreserved?(char) end)
    path = "/instances/#{segment.(name)}/files/artifacts/#{segment.(sent)}"
    RemoteArtifacts.drawn(json["preview"], row, path)
  end

  @doc "The machine and that machine's own key of a linked row's `key`, or nil for a row of this one."
  @spec split(String.t()) :: {String.t(), String.t()} | nil
  def split(key) do
    case String.split(key, "--", parts: 2) do
      [name, sent] -> {name, sent}
      _own -> nil
    end
  end

  defp narrowed(allowed, {:domain, domain}), do: Enum.filter(allowed, &(&1 == domain))
  defp narrowed(allowed, _all), do: allowed

  # Asking for the one domain leaves out a personal project's work on a work login. What that
  # machine opened of the other domain shows under All and under that domain.
  defp asks([only], :all), do: [domain: only, shared: 1]
  defp asks([only], {:domain, domain}) when domain != only, do: [domain: domain, shared: 1]
  defp asks(_allowed, {:domain, domain}), do: [domain: domain]
  defp asks(_both, _all), do: []

  # One without a domain is of Ontic's own agents, which a machine sends only over a link for both.
  # One of a project that the machine opened says so.
  defp row(json, name, domains) do
    row = RemoteArtifacts.row(json)

    if row && (row.domain in domains or shared?(row, json) or none?(row, domains)) do
      row
      |> RemoteArtifacts.each_version(&%{&1 | key: Remote.key(name, &1.key)})
      |> Map.put(:thread, thread(json["thread"], name))
      |> Map.put(:instance, name)
      |> Map.merge(turn(json["thread"], name))
    end
  end

  defp shared?(row, json), do: row.domain != nil and json["shared"] == true
  defp none?(row, domains), do: row.domain == nil and length(domains) > 1

  # An older Ontic names no turn and cannot open its thread at one.
  defp turn(%{"session_id" => id, "turn_seq" => seq}, name) when is_integer(seq) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> %{session_id: id, turn_seq: seq}
      :error -> %{session_id: name}
    end
  end

  defp turn(_none, name), do: %{session_id: name}

  defp thread(%{"path" => "/" <> path, "name" => "" <> _ = title} = json, name) do
    harness = Enum.find(Marks.harness_keys(), &(Atom.to_string(&1) == json["harness"]))
    mark = Remote.mark_of(json["mark"]) || (harness && :harness)

    thread = %{
      name: title,
      mark: mark,
      harness: harness,
      archived: json["archived"] == true,
      project: if(is_binary(json["project"]), do: json["project"])
    }

    case String.split(path, "/") do
      ["chat", slug] -> Map.put(thread, :path, Remote.thread_path(name, slug))
      ["sessions", id] -> Map.put(thread, :path, Remote.session_path(name, id))
      _unknown -> nil
    end
  end

  defp thread(_none, _name), do: nil
end
