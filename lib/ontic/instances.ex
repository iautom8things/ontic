defmodule Ontic.Instances do
  @moduledoc """
  Which Ontic instance this is, and which holds a project. This host's name,
  domains and seed set come from `Ontic.Instances.Config`
  (ontic.platform.instance_config), its harnesses from `Ontic.Instances.Harnesses`; its row in `instances` is the one
  with `self` true. Every project lives on this instance today, so
  `locality/1` answers `:local`. Pages and tools ask here instead of
  assuming, so a second instance changes this module and not its callers.

  The other machines the owner runs Ontic on are its peers, listed in
  peers.json in the config directory (ontic.platform.peer_registry).
  `load_peers/0` reads it, gives each peer a `self` false row and fills
  `Ontic.Fleet.Store`.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.Fleet.Store
  alias Ontic.Instances.Config
  alias Ontic.Ontology.Node
  alias Ontic.Projects.{Instance, Project}
  alias Ontic.Repo
  alias Ontic.Repo.Dialect

  @peer_name ~r/\A[a-z0-9][a-z0-9-]*\z/
  @domains %{"work" => :work, "personal" => :personal}

  @cached Mix.env() != :test

  @doc """
  This instance's row. Outside tests the first call per boot reconciles it
  (`reconcile!/0`) and keeps it in `:persistent_term`, so later calls run no
  query. Tests read the row each time and reconcile only when it is missing.
  """
  @spec local!() :: Instance.t()
  if @cached do
    def local! do
      case :persistent_term.get({__MODULE__, :local}, nil) do
        nil ->
          instance = reconcile!()
          :persistent_term.put({__MODULE__, :local}, instance)
          instance

        instance ->
          instance
      end
    end
  else
    def local!, do: self_row() || reconcile!()
  end

  @doc """
  Makes the `self` row match this host's config: name, host and domains.
  A database with no `self` row gets one, under the config's id when it
  names one. A row that already matches is left alone, so a second run
  writes nothing. The upsert targets the one-self index, so concurrent
  first calls all answer the one row.
  """
  @spec reconcile!() :: Instance.t()
  def reconcile! do
    wanted = Instance.local()

    case self_row() do
      %Instance{name: name, host: host, domains: domains} = row
      when name == wanted.name and host == wanted.host and domains == wanted.domains ->
        row

      _missing_or_stale ->
        Repo.insert!(wanted,
          on_conflict: {:replace, [:name, :host, :domains, :updated_at]},
          conflict_target: {:unsafe_fragment, "(self) WHERE self"}
        )

        self_row()
    end
  end

  defp self_row, do: Repo.one(from i in Instance, where: i.self)

  @doc "The `self` row's id, or nil in a database with no such row or not yet migrated."
  @spec self_id() :: Ecto.UUID.t() | nil
  def self_id do
    Repo.one(from i in Instance, where: i.self, select: i.id)
  rescue
    error ->
      if Dialect.missing_table?(error), do: nil, else: reraise(error, __STACKTRACE__)
  end

  @doc "This host's name, as the owner knows it."
  @spec name() :: String.t()
  def name, do: Config.get(:name)

  @doc """
  The address at which the owner's other devices open this machine in a browser, such as the one
  on the tailnet. Nil where only this machine itself can.
  """
  @spec web_address() :: String.t() | nil
  def web_address do
    Ontic.Env.get(OnticWeb.Endpoint, [])[:check_origin]
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "https://")))
    |> List.last()
  end

  @doc "The domains this host serves."
  @spec local_domains() :: [:work | :personal]
  def local_domains, do: Config.get(:domains)

  @doc "Whether Ontic offers temporary machines at all. By config, and off: then no machine is one and none keeps copies."
  @spec temporary_machines?() :: boolean()
  def temporary_machines?, do: Ontic.Env.get(:temporary_machines, false)

  @doc """
  Whether the owner marked this machine as one they will delete: with the switch on /instances
  (`Ontic.Fleet.Copies.switch/2`), and until they used it, as the instance file says.
  """
  @spec temporary?() :: boolean()
  def temporary?, do: temporary_machines?() and marked_temporary?()

  defp marked_temporary? do
    case switched_temporary() do
      nil -> Config.get(:lifetime) == :temporary
      on? -> on?
    end
  end

  # A release eval has no database.
  defp switched_temporary do
    if GenServer.whereis(Repo.get_dynamic_repo()),
      do: Ontic.Settings.Resolve.committed()["temporary"].value
  end

  @doc "Which seed set this host's database runs: `:home`, `:work` or `:starter`."
  @spec seed_set() :: Config.seed_set()
  def seed_set, do: Config.get(:seed_set)

  @doc "Command for issuing a setup code on this installation."
  @spec setup_command() :: String.t()
  def setup_command do
    case Ontic.Env.get(:setup_mode, :host) do
      :launcher -> "ontic setup-code"
      :public_dev -> "mix ontic.dev.setup"
      :host -> "ontic-bootstrap"
    end
  end

  @doc "Whether this host runs the starter seed set."
  @spec starter?() :: boolean()
  def starter?, do: seed_set() == :starter

  @doc """
  The harnesses this host runs: installed, and not turned off by the owner
  (`Ontic.Instances.Harnesses`). Whatever offers, starts or probes a harness asks here.
  """
  @spec enabled_harnesses() :: [Config.harness()]
  def enabled_harnesses, do: Ontic.Instances.Harnesses.enabled()

  @doc "Whether `harness` runs on this host."
  @spec harness_enabled?(atom()) :: boolean()
  def harness_enabled?(harness), do: harness in enabled_harnesses()

  @doc """
  Whether this host serves work only, so what has no project counts as
  work: a projectless agent, an agent-made project, a ticket on no project.
  """
  @spec work_default?() :: boolean()
  def work_default?, do: local_domains() == [:work]

  @doc "Where a project lives: `:local` for every project today."
  @spec locality(term()) :: :local
  def locality(_project), do: :local

  @doc "Whether a project lives on this instance."
  @spec local?(term()) :: boolean()
  def local?(project), do: locality(project) == :local

  ## Peers

  @typedoc "One peer as peers.json describes it. The file holds no secret."
  @type peer :: %{
          name: String.t(),
          ssh_target: String.t() | nil,
          remote_port: pos_integer(),
          ssh_key_path: String.t() | nil,
          allowed_domains: [:work | :personal],
          enabled: boolean(),
          they_connect: boolean(),
          may_call_here: boolean(),
          may_write_here: boolean(),
          may_ask_here: boolean(),
          may_start_here: boolean(),
          spillover_here: boolean(),
          accepts_offload: boolean(),
          may_terminal_here: boolean() | nil,
          whole_machine: boolean(),
          shared_projects: shares()
        }

  @typedoc """
  What a link with one domain gets of a project of the other domain that the owner shared:
  its threads and their messages, the changed files and the council rooms of these too, or with
  `:full` also what an agent did step by step.
  """
  @type shares :: :messages | :files | :full

  @doc "Where the peer list lives: peers.json in the config directory."
  @spec peers_path() :: Path.t()
  def peers_path, do: Path.join(Ontic.Paths.config_dir(), "peers.json")

  @doc """
  Reads the peer list at `path`: a JSON array of objects with `name`,
  `ssh_target` (none needed when `enabled` is false), `remote_port` (default
  4849), `ssh_key_path`,
  `allowed_domains` (work, personal or both), `enabled` (default true),
  `they_connect` (default false, `connects?/1`),
  `may_call_here` (default true, `may_call_here?/1`), `may_write_here`,
  `may_ask_here` and `may_start_here` (what that machine's agents may do here, each as
  `may_call_here` when missing), `spillover_here` (default false,
  `spillover_here?/1`), `accepts_offload` (default false, `accepts_offload?/1`),
  `may_terminal_here` (`may_terminal_here?/1`, and nil for a false without `terminals_off` beside it), `whole_machine` (default true with both domains and false
  with one, `whole_machine?/1`) and `shared_projects` (`messages`, `files` or `full`, read as `messages` when it is
  missing or anything else, `shared_projects/1`). A missing file is no
  peers. An entry with a bad field, a name that repeats, or this machine's
  name is refused with the reason, and the rest still load. A file other
  users can read loads with a warning.
  """
  @spec read_peers(Path.t()) ::
          {:ok, %{peers: [peer()], refused: [{String.t(), String.t()}]}} | {:error, String.t()}
  def read_peers(path \\ peers_path()) do
    case File.read(path) do
      {:ok, body} ->
        warn_mode(path)

        case Jason.decode(body) do
          {:ok, list} when is_list(list) -> {:ok, parse_peers(list, name())}
          {:ok, _other} -> {:error, "is not a JSON array of peers"}
          {:error, _} -> {:error, "is not valid JSON"}
        end

      {:error, :enoent} ->
        {:ok, %{peers: [], refused: []}}

      {:error, reason} ->
        {:error, "could not be read (#{:file.format_error(reason)})"}
    end
  end

  @doc """
  Parses decoded peer entries. `local_name` is this machine's name, which
  no peer may take.
  """
  @spec parse_peers([term()], String.t()) :: %{
          peers: [peer()],
          refused: [{String.t(), String.t()}]
        }
  def parse_peers(entries, local_name) do
    {peers, refused, _seen} =
      entries
      |> Enum.with_index(1)
      |> Enum.reduce({[], [], MapSet.new([local_name])}, &take_peer(&1, &2, local_name))

    %{peers: Enum.reverse(peers), refused: Enum.reverse(refused)}
  end

  defp take_peer({entry, index}, {peers, refused, seen}, local_name) do
    label = peer_label(entry, index)

    case parse_peer(entry) do
      {:ok, peer} ->
        if MapSet.member?(seen, peer.name),
          do: {peers, [{label, taken(peer.name, local_name)} | refused], seen},
          else: {[peer | peers], refused, MapSet.put(seen, peer.name)}

      {:error, reason} ->
        {peers, [{label, reason} | refused], seen}
    end
  end

  defp taken(name, name), do: "is this machine's name"
  defp taken(_name, _local), do: "repeats an earlier peer's name"

  defp peer_label(%{"name" => name}, _index) when is_binary(name), do: name
  defp peer_label(_entry, index), do: "peer #{index}"

  defp parse_peer(entry) when is_map(entry) do
    with {:ok, name} <- peer_name(entry["name"]),
         {:ok, port} <- remote_port(Map.get(entry, "remote_port", 4849)),
         {:ok, key_path} <- key_path(entry["ssh_key_path"]),
         {:ok, domains} <- allowed_domains(entry["allowed_domains"]),
         {:ok, enabled} <- flag("enabled", Map.get(entry, "enabled", true)),
         {:ok, they_connect} <- flag("they_connect", Map.get(entry, "they_connect", false)),
         {:ok, target} <- ssh_target(entry["ssh_target"], enabled),
         {:ok, may_call_here} <- flag("may_call_here", Map.get(entry, "may_call_here", true)),
         {:ok, may_write_here} <-
           flag("may_write_here", Map.get(entry, "may_write_here", may_call_here)),
         {:ok, may_ask_here} <-
           flag("may_ask_here", Map.get(entry, "may_ask_here", may_call_here)),
         {:ok, may_start_here} <-
           flag("may_start_here", Map.get(entry, "may_start_here", may_call_here)),
         {:ok, spillover_here} <- flag("spillover_here", Map.get(entry, "spillover_here", false)),
         {:ok, accepts_offload} <-
           flag("accepts_offload", Map.get(entry, "accepts_offload", false)),
         {:ok, may_terminal_here} <- terminals_word(entry),
         {:ok, whole_machine} <-
           flag("whole_machine", Map.get(entry, "whole_machine", length(domains) == 2)) do
      {:ok,
       %{
         name: name,
         ssh_target: target,
         remote_port: port,
         ssh_key_path: key_path,
         allowed_domains: domains,
         enabled: enabled,
         they_connect: they_connect and not enabled,
         may_call_here: may_call_here,
         may_write_here: may_write_here,
         may_ask_here: may_ask_here,
         may_start_here: may_start_here,
         spillover_here: spillover_here,
         accepts_offload: accepts_offload,
         may_terminal_here: may_terminal_here,
         whole_machine: whole_machine,
         shared_projects: shares(entry["shared_projects"])
       }}
    end
  end

  defp parse_peer(_entry), do: {:error, "is not a JSON object"}

  defp peer_name(name) when is_binary(name) do
    if Regex.match?(@peer_name, name) and not String.contains?(name, "--"),
      do: {:ok, name},
      else: {:error, "needs a name of lowercase letters, digits and single dashes"}
  end

  defp peer_name(_name), do: {:error, "needs a name"}

  # ssh would take a leading dash for an option.
  defp ssh_target("-" <> _option, _enabled),
    do: {:error, "needs an ssh_target with no leading dash"}

  defp ssh_target(target, _enabled) when is_binary(target) and target != "", do: {:ok, target}
  defp ssh_target(nil, false), do: {:ok, nil}
  defp ssh_target(_target, _enabled), do: {:error, "needs an ssh_target"}

  defp remote_port(port) when is_integer(port) and port in 1..65_535, do: {:ok, port}
  defp remote_port(_port), do: {:error, "needs a remote_port from 1 to 65535"}

  defp key_path(nil), do: {:ok, nil}
  defp key_path(path) when is_binary(path) and path != "", do: {:ok, path}
  defp key_path(_path), do: {:error, "needs ssh_key_path as a path"}

  defp allowed_domains(list) when is_list(list) and list != [] do
    parsed = Enum.map(list, &Map.get(@domains, &1))

    if nil in parsed,
      do: {:error, "lists a domain other than work and personal"},
      else: {:ok, Enum.filter([:work, :personal], &(&1 in parsed))}
  end

  defp allowed_domains(_other), do: {:error, "needs allowed_domains: work, personal or both"}

  defp flag(_field, value) when is_boolean(value), do: {:ok, value}
  defp flag(field, _value), do: {:error, "needs #{field} as true or false"}

  # The first builds with terminals stored false with every save of a link, so a false is the
  # owner's only with the mark beside it. They read the false alone.
  defp terminals_word(entry) do
    with {:ok, allowed?} <- flag("may_terminal_here", entry["may_terminal_here"] || false),
         {:ok, off?} <- flag("terminals_off", Map.get(entry, "terminals_off", false)) do
      cond do
        allowed? -> {:ok, true}
        off? -> {:ok, false}
        true -> {:ok, nil}
      end
    end
  end

  # A word this release does not know opens no more than the least.
  defp shares("files"), do: :files
  defp shares("full"), do: :full
  defp shares(_least_or_unknown), do: :messages

  defp warn_mode(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        Logger.warning("#{path} can be read by other users. Run chmod 600 on it.")

      _private_or_gone ->
        :ok
    end
  end

  @doc """
  Whether `peer` is linked although this machine cannot open a connection to it: its entry
  says `"enabled": false` and `"they_connect": true`. This machine then starts no tunnel. The
  peer fetches its messages and answers questions on the stream it holds open here
  (`Ontic.Fleet.Line`). An older release reads such an entry as switched off.
  """
  @spec connects?(map()) :: boolean()
  def connects?(peer), do: Map.get(peer, :they_connect, false)

  @doc """
  Whether the machine `name` may call this one. False when its peers.json
  entry says `"may_call_here": false`: this machine calls it and shows what
  runs there, but refuses its calls and fetches no signed facts and no sessions
  from it. What its agents may write and read here has flags of its own, and the facts
  of shared projects go by the one for reading (`Ontic.Fleet.FactSync.domains/1`), as
  this machine opens the link for them. Reads the file each time, so an edit holds from the next request.
  A machine the file does not list may call with its operator key, and its agents
  may do nothing here. A file Ontic cannot
  read, or an entry it refused, lets nobody through, since the setting may be
  in the part it could not read.
  """
  @spec may_call_here?(String.t()) :: boolean()
  def may_call_here?(name), do: allows?(name, :may_call_here, true)

  @doc """
  Whether agents on the machine `name` may write to agents here, also when this
  machine fetches their messages. As `may_call_here?/1` when its entry does not say, and
  false for a machine the file does not list. A message wakes or resumes a conversation
  that exists and opens no new thread.
  """
  @spec may_write_here?(String.t()) :: boolean()
  def may_write_here?(name), do: allows?(name, :may_write_here, false)

  @doc """
  Whether agents on the machine `name` may read threads, sessions and memory here. As
  `may_call_here?/1` when its entry does not say, and false for a machine the file does
  not list.
  """
  @spec may_ask_here?(String.t()) :: boolean()
  def may_ask_here?(name), do: allows?(name, :may_ask_here, false)

  @doc "The one domain the link to `name` serves, or nil for both and for a machine that is not listed."
  @spec only_domain(String.t()) :: :work | :personal | nil
  def only_domain(name) do
    with {:ok, %{peers: peers}} <- read_peers(),
         %{allowed_domains: [domain]} <- Enum.find(peers, &(&1.name == name)) do
      domain
    else
      _both_or_unlisted -> nil
    end
  end

  @doc """
  What the link to `name` gets of the projects that the owner shared with it. Only the sheet of the
  link on this machine sets it: no route, no agent and no other machine does.
  """
  @spec shared_projects(String.t()) :: shares()
  def shared_projects(name) do
    with {:ok, %{peers: peers}} <- read_peers(),
         %{shared_projects: shares} <- Enum.find(peers, &(&1.name == name)) do
      shares
    else
      _unlisted_or_unread -> :messages
    end
  end

  @doc "Whether agents on the machine `name` may do any of the three things here."
  @spec agents_may_act_here?(String.t()) :: boolean()
  def agents_may_act_here?(name),
    do: may_write_here?(name) or may_ask_here?(name) or may_start_here?(name)

  @doc "Why an agent on `name` may not `do` something here, and who can change that."
  @spec refusal(String.t(), :write | :ask | :start | :stop | :wake) :: String.t()
  def refusal(name, act) do
    words =
      case act do
        :write -> "write to agents there"
        :ask -> "read threads and memory there"
        :start -> "start work there"
        :stop -> "stop a worker it did not start there"
        :wake -> "set a worker that has ended to work there again"
      end

    "#{name()} does not let #{name} #{words}. The owner can allow it in #{name()}'s link to #{name}."
  end

  @doc """
  Whether an agent on the machine `name` may start work here by naming this
  machine. False when its entry says `"may_start_here": false`: it may still
  write to agents here. False too for a machine the file does not list.
  Otherwise as `may_call_here?/1`.
  """
  @spec may_start_here?(String.t()) :: boolean()
  def may_start_here?(name), do: allows?(name, :may_start_here, false)

  @doc """
  Whether work from the machine `name` may come here by itself. Only an entry
  that says `"spillover_here": true` lets it (ontic.decision.where_work_starts).
  """
  @spec spillover_here?(String.t()) :: boolean()
  def spillover_here?(name), do: allows?(name, :spillover_here, false)

  @doc """
  Whether this machine keeps copies for the temporary machine `name`. Only an entry that
  says `"accepts_offload": true` lets it, and a machine that is temporary itself keeps
  none (ontic.decision.temporary_machine_copies).
  """
  @spec accepts_offload?(String.t()) :: boolean()
  def accepts_offload?(name),
    do: temporary_machines?() and not temporary?() and allows?(name, :accepts_offload, false)

  @doc """
  Whether the owner on the machine `name` may open and use the terminals here. Its entry says yes
  with `"may_terminal_here": true`, and no with `"terminals_off": true` beside a false. One that
  says neither lets them where that machine may start work
  here or manages this one, since it can run commands here already
  (ontic.decision.terminals_need_no_setup). A machine the file does not list may not.
  """
  @spec may_terminal_here?(String.t()) :: boolean()
  def may_terminal_here?(name) do
    with {:ok, %{peers: peers}} <- read_peers(),
         %{} = peer <- Enum.find(peers, &(&1.name == name)) do
      if is_nil(peer.may_terminal_here), do: runs_here?(peer), else: peer.may_terminal_here
    else
      _unlisted_or_unread -> false
    end
  end

  @doc "Whether a linked machine, as `read_peers/1` gives it, may start work here or manages this one."
  @spec runs_here?(peer()) :: boolean()
  def runs_here?(peer),
    do: peer.may_call_here and (peer.may_start_here or peer.whole_machine)

  @doc """
  Whether the owner on the machine `name` manages this one from there: its settings, programs,
  logins, updates and commands (ontic.decision.one_shared_project). The entry says so with
  `"whole_machine": true`, and nothing in the database changes it.
  """
  @spec whole_machine?(String.t()) :: boolean()
  def whole_machine?(name), do: allows?(name, :whole_machine, false)

  defp allows?(name, field, unlisted) do
    case read_peers() do
      {:ok, %{peers: peers, refused: refused}} ->
        case Enum.find(peers, &(&1.name == name)) do
          nil -> unlisted and not List.keymember?(refused, name, 0)
          peer -> Map.fetch!(peer, field)
        end

      {:error, _why} ->
        false
    end
  end

  @doc """
  Makes the `self` false rows match `peers`: a row for each peer, named
  for it with its allowed domains, and no row for a machine the list
  dropped unless it was retired or a project or node still names it. The `self` row is never
  read for writing, so a peer can never change it. Answers the rows by
  peer name.
  """
  @spec reconcile_peers!([peer()]) :: %{String.t() => Instance.t()}
  def reconcile_peers!(peers) do
    {:ok, rows} =
      Repo.transaction(fn ->
        existing = Map.new(Repo.all(from i in Instance, where: not i.self), &{&1.name, &1})
        names = Enum.map(peers, & &1.name)

        drop_stale_peers(names)

        Map.new(peers, fn peer -> {peer.name, upsert_peer(existing[peer.name], peer)} end)
      end)

    rows
  end

  defp upsert_peer(nil, peer) do
    Repo.insert!(%Instance{
      name: peer.name,
      host: peer.name,
      self: false,
      domains: peer.allowed_domains
    })
  end

  defp upsert_peer(%Instance{domains: domains} = row, %{allowed_domains: domains}), do: row

  defp upsert_peer(row, peer),
    do: row |> Ecto.Changeset.change(domains: peer.allowed_domains) |> Repo.update!()

  defp drop_stale_peers(names) do
    Repo.delete_all(
      from i in Instance,
        where:
          not i.self and i.name not in ^names and is_nil(i.retired_at) and
            i.id not in subquery(from p in Project, select: p.home_instance_id) and
            i.id not in subquery(from n in Node, select: n.home_instance_id)
    )
  end

  @doc """
  Reads peers.json, reconciles the peers' rows and makes
  `Ontic.Fleet.Store` hold exactly the peers it lists, each `:offline`
  with its row's `last_seen_at` until a transport reaches it. A refused
  entry logs a warning naming it and why.
  """
  @spec load_peers(Path.t()) :: {:ok, [Store.peer()]} | {:error, String.t()}
  def load_peers(path \\ peers_path()) do
    with {:ok, %{peers: peers, refused: refused}} <- read_peers(path) do
      for {label, reason} <- refused,
          do: Logger.warning("peers.json: #{label} #{reason}, so Ontic skips it.")

      rows = reconcile_peers!(peers)

      fleet =
        for peer <- peers do
          row = rows[peer.name]

          Map.merge(peer, %{status: :offline, instance_id: row.id, last_seen_at: row.last_seen_at})
        end

      :ok = Store.replace(fleet)
      {:ok, fleet}
    end
  end

  @doc """
  Sanitized read-only peer status summaries for tools and views.

  Merges live `Ontic.Fleet.Store` state with configured `peers.json` entries
  and strips transport/SSH fields (`ssh_target`, `ssh_key_path`, `remote_port`,
  `snapshot`, `error`) so callers outside the fleet layer never handle operator
  connection details. Its domains are those that agents have on both sides
  (`Ontic.Fleet.Served`). A peer that only connects to this machine counts as on, and as
  online while its event stream is open.
  """
  @spec peer_statuses() :: [
          %{
            name: String.t(),
            enabled: boolean(),
            allowed_domains: [:work | :personal],
            status: Store.status(),
            last_seen_at: DateTime.t() | nil
          }
        ]
  def peer_statuses do
    by_name = Map.new(Store.list(), &{&1.name, sanitize_peer_status(&1)})

    file_peers =
      case read_peers() do
        {:ok, %{peers: peers}} -> peers
        _ -> []
      end

    Enum.reduce(file_peers, by_name, fn peer, acc ->
      Map.put_new(acc, peer.name, sanitize_peer_status(peer))
    end)
    |> Map.values()
  end

  @doc """
  What the linked machine `name` calls itself, as its last snapshot says, or nil when that
  is not known, the same name or this machine's.
  """
  @spec calls_itself(String.t()) :: String.t() | nil
  def calls_itself(name) do
    with %{snapshot: %{"instance" => own}} when is_binary(own) <- Store.get(name),
         false <- own in ["", name, name()] do
      own
    else
      _unknown_or_same -> nil
    end
  end

  defp sanitize_peer_status(peer) do
    connects? = connects?(peer)

    %{
      name: peer.name,
      enabled: Map.get(peer, :enabled, true) or connects?,
      allowed_domains: Ontic.Fleet.Served.both(peer.name, Map.get(peer, :allowed_domains, [])),
      status:
        if(connects? and Ontic.Fleet.Line.open?(peer.name),
          do: :online,
          else: Map.get(peer, :status) || :offline
        ),
      last_seen_at: Map.get(peer, :last_seen_at)
    }
  end
end
