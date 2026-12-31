defmodule OnticWeb.LinkedInputs do
  @moduledoc """
  What the backfill of a project on a linked machine reads: its sessions and its sources
  (ontic.web.project.req.linked_inputs). It is the part of `OnticWeb.LinkedBackfill` that comes
  before the run, over the same address.

  A link for one domain gets that machine's own sessions of its domain's logins alone. It hears of
  no other machine, of no session it may not see and not that there is one.
  """
  alias Ontic.{Archive, Domains, Handover, Instances, Paths}
  alias Ontic.Backfill.SessionDiscovery
  alias Ontic.Fleet.SessionPull
  alias Ontic.Jobs.Backfill.ImportSessions
  alias Ontic.Projects.{LeadPin, Project}
  alias OnticWeb.ProjectLive.Backfill, as: BackfillTab
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab

  @steps ~w(import add-source remove-source ask-pm missed)
  @gone "That is not there any more. Look at it again."
  @hosts ~w(ok offline needs_update domain_excluded one_way busy repo_not_on_host no_remote_key
            domain_mismatch error)a

  @type domain :: :work | :personal
  @type done :: :ok | {:ok, String.t()} | {:warn, String.t()} | {:error, String.t()}

  ## The machine that answers

  @doc "The steps of the owner that `run/3` takes."
  @spec steps() :: [String.t()]
  def steps, do: @steps

  @doc """
  The sessions and sources of `project` for a link that serves `only`, or both domains with nil.
  `unread` are the sources that the next pass reads first, or nil before the first pass ended.
  """
  @spec state(Project.t(), map() | nil, [map()] | nil, domain() | nil) :: map()
  def state(project, list, unread, only) do
    archive = Archive.for_project(project)

    %{
      "alone" => only != nil,
      "domain" => project.domain,
      "repo" => project.repo_key != nil,
      "files" => if(archive, do: length(archive.files), else: 0),
      "import" => brought(ImportSessions.last(project), only),
      "list" => list && list(list, unread),
      "kinds" => kinds(project, only),
      "ask" => asks?(project),
      "missed" => if(Handover.handover?(project), do: HandoverTab.missed_count(project), else: 0)
    }
  end

  defp list(list, unread) do
    %{
      "id" => list.id,
      "status" => list.status,
      "sources" =>
        for source <- list.sources do
          %{
            "kind" => source["kind"],
            "name" => Paths.names_only(source["name"] || ""),
            "read" => unread != nil and source not in unread
          }
        end
    }
  end

  # The Slack login here has no domain, so a link for personal projects alone does not use it.
  defp kinds(project, :personal), do: BackfillTab.kinds(project) -- ["slack"]
  defp kinds(project, _work_or_both), do: BackfillTab.kinds(project)

  defp asks?(project), do: project.lead_agent_id != nil and LeadPin.elsewhere(project) == nil

  # A link for one domain gets of an import what it may see of its sessions, and no count of more.
  defp brought(nil, _only), do: nil

  defp brought(%{active?: true} = import, only) do
    case Enum.filter(import.sessions, &open?(&1, only)) do
      [] -> nil
      sessions -> %{"total" => length(sessions), "done" => min(import.done, length(sessions))}
    end
  end

  defp brought(
         %{report: %{"imported" => imported, "skipped" => skipped, "failed" => failed}},
         only
       ) do
    open = fn entries ->
      for entry <- entries, open?(%{session(entry) | host: entry["host"]}, only), do: entry
    end

    %{
      "imported" => length(open.(imported)),
      "left" =>
        for entry <- open.(skipped ++ failed) do
          %{
            "host" => host(entry["host"]),
            "session_id" => entry["session_id"],
            "why" =>
              if(only != nil and entry["held"] == true,
                do: "Another project already holds this session.",
                else: Paths.names_only(entry["why"])
              )
          }
        end
    }
  end

  defp brought(_ended_without_one, _only), do: nil

  @doc "The sessions of `project`'s repo, of this machine and for both domains of its linked ones too."
  @spec scan(Project.t(), domain() | nil) :: map()
  def scan(%{repo_key: nil}, _only), do: %{"hosts" => []}

  def scan(project, only) do
    hosts =
      if only, do: [project |> SessionPull.here() |> own(only)], else: SessionPull.scan(project)

    %{
      "hosts" =>
        for host <- hosts do
          sessions = SessionDiscovery.import_state(project, host.sessions)
          json = SessionDiscovery.to_json(%{host | sessions: sessions})

          Map.merge(json, %{
            "host" => host(host.host),
            "error" => host.error && Paths.names_only(host.error),
            "sessions" => Enum.zip_with(json["sessions"], sessions, &json/2)
          })
        end
    }
  end

  # That a repo is of the other domain reads as one that is not here.
  defp own(host, only) do
    status = if host.status == :domain_mismatch, do: :repo_not_on_host, else: host.status
    sessions = Enum.filter(host.sessions, &open?(&1, only))
    %{host | status: status, sessions: sessions, skipped_ontic_sessions: 0}
  end

  defp json(json, %{host: host, import_state: state}) do
    json
    |> Map.delete("cwd")
    |> Map.merge(%{
      "host" => host(host),
      "imported" => state != :new,
      "grew" => with({:grew, bytes} <- state, do: bytes, else: (_none -> nil))
    })
  end

  # The owner can know this machine under another name there, so its own name is left out.
  defp host(name), do: if(name != Instances.name(), do: name)

  defp open?(_session, nil), do: true

  defp open?(session, only) do
    login = {session.harness, session.profile}

    session.host == Instances.name() and Domains.known?(login) and
      Domains.domain_of(login) == only
  end

  defp session(json) do
    %{
      host: json["host"] || Instances.name(),
      harness: Archive.harness(json["harness"]),
      profile: json["profile"],
      session_id: json["session_id"]
    }
  end

  @doc "Does one step of the owner's on `project`, whose list of sources is `list`."
  @spec run(Project.t(), map() | nil, map(), domain() | nil) :: done()
  def run(project, _list, %{"step" => "import", "sessions" => [_ | _] = named}, only) do
    sessions = for %{} = json <- named, do: session(json)

    cond do
      project.repo_key == nil or
          not Enum.all?(sessions, &(Archive.valid_session?(&1) and open?(&1, only))) ->
        {:error, "Those sessions are not there any more. Scan again."}

      match?({:ok, _job}, ImportSessions.enqueue(project, sessions)) ->
        :ok

      true ->
        {:error, "The import did not start. Try again."}
    end
  end

  def run(project, list, %{"step" => "add-source", "kind" => kind, "value" => value}, only)
      when is_binary(value) do
    value = String.trim(value)

    cond do
      kind not in kinds(project, only) -> {:error, @gone}
      hidden?(kind, value, only) -> {:error, "Add that folder on #{Instances.name()}."}
      true -> add(project, list, kind, value, only)
    end
  end

  def run(project, %{id: id} = list, %{"step" => "remove-source", "list" => id, "i" => i}, _only)
      when is_binary(i) do
    with :none <- BackfillTab.remove_source(project, list, i), do: {:error, @gone}
  end

  def run(project, _list, %{"step" => "ask-pm"}, only) do
    asked =
      if Handover.handover?(project),
        do: HandoverTab.ask_pm(project),
        else: BackfillTab.ask_lead(project)

    case asked do
      :ok -> {:ok, "Asked the PM. Its list shows here when it proposes one."}
      {:error, why} -> {:error, "The PM did not get your request: #{why(why, only)}"}
    end
  end

  def run(project, _list, %{"step" => "missed", "text" => text}, only) when is_binary(text) do
    with true <- Handover.handover?(project) and String.trim(text) != "",
         {:ok, _question} <- HandoverTab.add_missed(project, String.trim(text)) do
      case HandoverTab.tell_missed(project, String.trim(text)) do
        :ok -> {:ok, "Added. The PM is looking for the answer."}
        {:error, why} -> {:warn, "Added, but the PM did not get it: #{why(why, only)}"}
      end
    else
      false -> {:error, @gone}
      {:error, _reason} -> {:error, "Could not add it. Try again."}
    end
  end

  def run(_project, _list, _params, _only), do: {:error, @gone}

  # What a refusal of the runtime names, such as a login or a machine, can be of the other domain.
  defp why(why, nil), do: why
  defp why(_why, _only), do: "look at its thread on #{Instances.name()}."

  defp add(project, list, kind, value, only) do
    with {:ok, source} <- BackfillTab.find_source(kind, value, project),
         {:error, why} <- BackfillTab.add_source(project, list, source) do
      # A refused list names the boards of this machine.
      if only != nil and why =~ "bw.list",
        do: {:error, "The source was not saved. Try again."},
        else: {:error, why}
    end
  end

  # A folder that is not known to be of the link's domain, said before anybody looks if it is there.
  defp hidden?(kind, value, only) when only != nil and kind in ~w(bw artifacts),
    do:
      String.starts_with?(value, ["/", "~"]) and
        BackfillTab.board_domain(Path.expand(value)) != only

  defp hidden?(_kind, _value, _only), do: false

  ## The machine the owner looks from

  @doc "The sessions and sources as the machine `name` sent them, or nil from an older Ontic."
  @spec read(term(), String.t()) :: map() | nil
  def read(%{"kinds" => kinds} = json, name) when is_list(kinds) do
    %{
      alone?: json["alone"] == true,
      domain: if(json["domain"] == "personal", do: :personal, else: :work),
      repo?: json["repo"] == true,
      files: number(json["files"]),
      import: read_import(json["import"], name),
      importing?: match?(%{"total" => _more}, json["import"]),
      list: read_list(json["list"]),
      unread: for(%{"read" => false} = source <- rows(json["list"]), do: source(source)),
      kinds: Enum.filter(kinds, &(&1 in ~w(slack bw jira artifacts))),
      ask?: json["ask"] == true,
      missed: number(json["missed"])
    }
  end

  def read(_none, _name), do: nil

  # As the page here hears of an import of its own. An entry counts, also where nothing names it.
  defp read_import(%{"total" => total, "done" => done}, _name)
       when is_integer(total) and is_integer(done),
       do: %{imported: List.duplicate(nil, done), skipped: [], failed: [], total: total}

  defp read_import(%{"imported" => imported, "left" => left}, name)
       when is_integer(imported) and is_list(left) do
    failed =
      for %{"session_id" => "" <> _ = id, "why" => "" <> _ = why} = entry <- left,
          do: %{host: entry["host"] || name, session_id: id, why: why}

    %{imported: List.duplicate(nil, imported), skipped: [], failed: failed, total: nil}
  end

  defp read_import(_none, _name), do: nil

  defp read_list(%{"id" => "" <> _ = id} = json) do
    status = if json["status"] == "approved", do: :approved, else: :proposed
    %{id: id, status: status, sources: Enum.map(rows(json), &source/1)}
  end

  defp read_list(_none), do: nil

  defp rows(%{"sources" => sources}) when is_list(sources),
    do: for(%{"kind" => "" <> _, "name" => "" <> _} = source <- sources, do: source)

  defp rows(_none), do: []

  defp source(json), do: Map.take(json, ["kind", "name"])

  @doc "What the machine `name` found, as `Ontic.Fleet.SessionPull.scan/1` gives it, or nil."
  @spec read_scan(term(), String.t()) :: [map()] | nil
  def read_scan(%{"hosts" => hosts}, name) when is_list(hosts) do
    # Its own row comes first, also when a machine linked to it has the name that it has here.
    hosts = for %{} = json <- hosts, do: Map.put(json, "host", json["host"] || name)

    for %{"host" => host} = json <- Enum.uniq_by(hosts, & &1["host"]) do
      json
      |> Map.delete("sessions")
      |> SessionDiscovery.from_json()
      |> Map.merge(%{
        host: host,
        status: Enum.find(@hosts, :error, &(to_string(&1) == json["status"])),
        error: if(is_binary(json["error"]), do: json["error"]),
        sessions: json["sessions"] |> List.wrap() |> Enum.flat_map(&read_session(&1, host))
      })
    end
  end

  def read_scan(_unknown, _name), do: nil

  defp read_session(json, host) do
    for session <- SessionDiscovery.from_json(%{"sessions" => [named(json, host)]}).sessions do
      Map.merge(session, %{
        host: host,
        import_state:
          case json do
            %{"grew" => bytes} when is_integer(bytes) -> {:grew, bytes}
            %{"imported" => true} -> :imported
            _new -> :new
          end
      })
    end
  end

  defp named(%{} = json, host), do: Map.put(json, "host", host)
  defp named(json, _host), do: json

  @doc "The `sessions` that the owner picked, as the machine `name` takes them."
  @spec picked([map()], String.t()) :: [map()]
  def picked(sessions, name) do
    for s <- sessions do
      %{
        "host" => if(s.host != name, do: s.host),
        "harness" => s.harness,
        "profile" => s.profile,
        "session_id" => s.session_id
      }
    end
  end

  defp number(n) when is_integer(n), do: n
  defp number(_none), do: 0
end
