defmodule Ontic.Fleet.Store do
  @moduledoc """
  What Ontic knows about the other machines in the owner's fleet, in memory
  (ontic.platform.fleet_store). It owns two ETS tables:

    * `:ontic_fleet`, one entry per configured peer: its config from
      peers.json (`Ontic.Instances.load_peers/0`), its instances row id,
      `last_seen_at` and `status`, `:offline` until a transport reaches it.
      Its `Ontic.Fleet.Peer` keeps the live part current: the status, the
      last snapshot, the failure and when it began.
    * `:ontic_fleet_idem`, idempotency keys for requests sent to a peer,
      each kept 10 minutes and then swept.
    * `:ontic_fleet_pages`, the newest page of a peer's thread as that
      machine last sent it, so the thread opens with its messages at once
      (ontic.web.threads.req.remote_first_page).

  All three are public, so any process reads and writes them without a
  call; this process only owns them and sweeps expired keys. In `:test`
  every entry sits under the async test that wrote it
  (`Ontic.Env.async_owner/0`), so async tests each see their own fleet.
  Started with `load: true`, it loads peers.json once after boot.
  """
  use GenServer

  require Logger

  @fleet :ontic_fleet
  @idem :ontic_fleet_idem
  @pages :ontic_fleet_pages
  @before ~w(cursor earlier_turns earlier_agent_turns)
  @page_most 200
  @idem_ttl_ms to_timeout(minute: 10)
  @sweep_ms to_timeout(minute: 1)

  @typedoc "One configured peer as the pages read it."
  @type peer :: %{
          required(:name) => String.t(),
          required(:ssh_target) => String.t() | nil,
          required(:remote_port) => pos_integer(),
          required(:ssh_key_path) => String.t() | nil,
          required(:allowed_domains) => [:work | :personal],
          required(:enabled) => boolean(),
          required(:status) => status(),
          required(:last_seen_at) => DateTime.t() | nil,
          optional(:may_call_here) => boolean(),
          optional(:they_connect) => boolean(),
          optional(:line) => boolean(),
          optional(:instance_id) => Ecto.UUID.t() | nil,
          optional(:snapshot) => map() | nil,
          optional(:put_away) => Ontic.Fleet.Remote.kept_lists() | nil,
          optional(:refused_update) => {:build, String.t() | nil},
          optional(:error) => String.t() | nil,
          optional(:database_gone) => DateTime.t() | nil,
          optional(:database_hand) => boolean(),
          optional(:restarting) => DateTime.t() | nil,
          optional(:failed_at) => DateTime.t() | nil
        }

  @typedoc "Whether Ontic reaches a peer now, and if not, why."
  @type status :: :online | :offline | :auth_error | :degraded

  # What a peer's process learns while it runs. Reloading peers.json keeps it.
  @live [:status, :snapshot, :error, :failed_at, :database_gone, :database_hand] ++
          [:put_away, :refused_update, :kept_answers, :restarting]

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Every peer, by name."
  @spec list() :: [peer()]
  def list do
    scope = scope()

    @fleet
    |> safe_match({{scope, :_}, :"$1"})
    |> Enum.map(fn [peer] -> counted(peer) end)
    |> Enum.sort_by(& &1.name)
  end

  @doc "The peer named `name`, or nil."
  @spec get(String.t()) :: peer() | nil
  def get(name), do: with(%{} = peer <- kept(name), do: counted(peer))

  @doc "Whether the owner has the peer named `name` on, as its entry says, whatever connects now."
  @spec set_on?(String.t()) :: boolean()
  def set_on?(name), do: match?(%{enabled: true}, kept(name))

  # The entry as it is kept. Its `enabled` is the owner's and nothing here changes it.
  defp kept(name) do
    case safe_lookup(@fleet, {scope(), name}) do
      [{_key, peer}] -> peer
      [] -> nil
    end
  end

  # One that answers over the stream it holds open here counts as on for who reads it, so the
  # pages treat it as every linked machine.
  defp counted(%{line: true} = peer), do: %{peer | enabled: true}
  defp counted(peer), do: peer

  @doc """
  Whether the peer named `name`, or `peer` itself, is read over the stream it holds open here and
  takes no act that way, so the pages offer none (ontic.platform.line_requests).
  """
  @spec reads_only?(String.t() | map()) :: boolean()
  def reads_only?(name) when is_binary(name),
    do: safe_match(@fleet, {{scope(), name}, %{line: :"$1"}}) == [[true]]

  def reads_only?(peer), do: peer[:line] == true

  @doc "The domains that the entry of the peer named `name` has here, without its snapshot, or nil."
  @spec domains(String.t()) :: [:work | :personal] | nil
  def domains(name) do
    case safe_match(@fleet, {{scope(), name}, %{allowed_domains: :"$1"}}) do
      [[domains]] -> domains
      [] -> nil
    end
  end

  @doc "Writes one peer, keyed by its name."
  @spec put(peer()) :: :ok
  def put(%{name: name} = peer) do
    :ets.insert(@fleet, {{scope(), name}, peer})
    :ok
  end

  @doc """
  Applies `fun` to the peer named `name` and writes the result. A peer
  no longer configured stays gone. When another process wrote the peer meanwhile, `fun` runs
  again on what it wrote, so no change is lost and `fun` must have no side effects.
  """
  @spec update(String.t(), (peer() -> peer())) :: :ok
  def update(name, fun), do: change(name, &(&1 |> counted() |> fun.() |> own(&1)))

  defp change(name, fun) do
    case kept(name) do
      nil -> :ok
      peer -> if swap(@fleet, name, peer, fun.(peer)), do: :ok, else: change(name, fun)
    end
  end

  defp own(new, %{line: true, enabled: set?}), do: %{new | enabled: set?}
  defp own(new, _kept), do: new

  # Writes `new` only where `old` still stands. Both hold what another machine sent, so they are
  # compared as constants: in the pattern itself an atom of them could match anything.
  defp swap(table, key, old, new) do
    same = {:"=:=", :"$1", {:const, old}}
    row = {{{:element, 1, :"$_"}, {:const, new}}}
    :ets.select_replace(table, [{{{scope(), key}, :"$1"}, [same], [row]}]) == 1
  end

  @doc """
  Makes the fleet exactly `peers`: writes each and drops the rest. A peer
  already in the fleet keeps what its process learned (status, snapshot,
  failure) and the later of the two `last_seen_at`.
  """
  @spec replace([peer()]) :: :ok
  def replace(peers) do
    scope = scope()
    keep = MapSet.new(peers, & &1.name)

    for [name] <- :ets.match(@fleet, {{scope, :"$1"}, :_}),
        name not in keep,
        do: :ets.delete(@fleet, {scope, name})

    for %{name: name} = peer <- peers do
      if get(name), do: change(name, &keep_live(peer, &1)), else: put(peer)
    end

    :ok
  end

  defp keep_live(peer, old) do
    peer
    |> Map.merge(Map.take(old, @live))
    |> Map.put(:last_seen_at, latest(peer.last_seen_at, old[:last_seen_at]))
    |> keep_line(old)
  end

  defp keep_line(%{they_connect: true} = peer, %{line: true}), do: on_line(peer, true)
  defp keep_line(peer, _old), do: peer

  @doc """
  Whether this machine opens the link to `peer` itself. One that is read over the stream it
  holds open here counts as online too, but it fetches its messages, syncs facts and updates
  from its own side, so what starts those here asks this first.
  """
  @spec opens?(peer()) :: boolean()
  def opens?(peer), do: peer.enabled and peer[:line] != true

  @doc """
  `peer`, which only connects to this machine, as one that answers requests over the stream it
  holds open here (`Ontic.Fleet.Transport.Line`), or as one that does not. While it answers
  `get/1` and `list/0` give it as on. The owner's setting stays what it is.
  """
  @spec on_line(peer(), boolean()) :: peer()
  def on_line(peer, true), do: Map.put(peer, :line, true)

  def on_line(%{line: true} = peer, false),
    do: Map.merge(peer, %{line: false, status: :offline, snapshot: nil, error: nil})

  def on_line(peer, false), do: peer

  defp latest(nil, b), do: b
  defp latest(a, nil), do: a
  defp latest(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  @doc "The newest page of the peer `name`'s thread `slug` as last read, or nil."
  @spec page(String.t(), String.t()) :: map() | nil
  def page(name, slug) do
    case safe_lookup(@pages, {scope(), {name, slug}}) do
      [{_key, page}] -> page
      [] -> nil
    end
  end

  @doc """
  Keeps `page`, the newest page of the peer `name`'s thread `slug`, and answers
  what is kept. Older entries read before stay above it while the two still
  meet and hold at most 200 entries.
  """
  @spec put_page(String.t(), String.t(), map()) :: map()
  def put_page(name, slug, page), do: update_page(name, slug, &join(&1, page))

  # Works out what to keep of a thread from what is kept, nil for nothing. Two windows on one
  # thread write it at once, so when another process wrote meanwhile, it is worked out again.
  defp update_page(name, slug, fun) do
    key = {name, slug}
    old = page(name, slug)
    new = fun.(old)

    written? =
      cond do
        new == old -> true
        old == nil -> :ets.insert_new(@pages, {{scope(), key}, new})
        true -> swap(@pages, key, old, new)
      end

    if written?, do: new, else: update_page(name, slug, fun)
  end

  defp join(
         %{"entries" => old, "cursor" => _cursor} = kept,
         %{"entries" => [%{"id" => id} | _] = new} = page
       ) do
    case Enum.split_while(old, &(&1["id"] != id)) do
      {[_ | _] = older, [_ | _]} when length(older) + length(new) <= @page_most ->
        %{page | "entries" => older ++ new} |> begins_as(kept)

      _apart ->
        page
    end
  end

  defp join(_none, page), do: page

  @doc "Puts the older `page` read before `cursor` above the kept one, up to 200 entries."
  @spec put_earlier(String.t(), String.t(), String.t(), map()) :: :ok
  def put_earlier(name, slug, cursor, %{"entries" => older} = page) do
    update_page(name, slug, fn kept ->
      with %{"entries" => entries, "cursor" => ^cursor} <- kept,
           true <- length(older) + length(entries) <= @page_most do
        %{kept | "entries" => older ++ entries} |> begins_as(page)
      else
        _apart -> kept
      end
    end)

    :ok
  end

  def put_earlier(_name, _slug, _cursor, _page), do: :ok

  @doc "Writes new and changed `entries` into the page kept for a thread, if there is one."
  @spec add_entries(String.t(), String.t(), [map()]) :: :ok
  def add_entries(name, slug, entries) do
    update_page(name, slug, &with_entries(&1, entries))
    :ok
  end

  defp with_entries(%{"entries" => old} = page, entries) do
    changed = Map.new(entries, &{&1["id"], &1})
    known = MapSet.new(old, & &1["id"])
    old = Enum.map(old, &Map.get(changed, &1["id"], &1))
    all = old ++ Enum.reject(entries, &(&1["id"] in known))

    # Cut at the top, it no longer meets its cursor, so no page joins it.
    if length(all) > @page_most,
      do: %{page | "entries" => Enum.take(all, -50)} |> begins_as(%{}),
      else: %{page | "entries" => all}
  end

  defp with_entries(none, _entries), do: none

  # What a page says of what comes before it goes with its first entry.
  defp begins_as(page, other) do
    page |> Map.drop(@before) |> Map.merge(Map.take(other, @before))
  end

  @doc "Drops the kept page of every thread not in `threads`, `{name, slug}` each."
  @spec keep_pages(MapSet.t({String.t(), String.t()})) :: :ok
  def keep_pages(threads) do
    scope = scope()

    for [thread] <- safe_match(@pages, {{scope, :"$1"}, :_}),
        thread not in threads,
        do: :ets.delete(@pages, {scope, thread})

    :ok
  end

  @doc "Drops the page of the peer `name`'s thread `slug`, which that machine no longer shows here."
  @spec drop_page(String.t(), String.t()) :: true
  def drop_page(name, slug), do: :ets.delete(@pages, {scope(), {name, slug}})

  @doc """
  Remembers `value` under the idempotency `key` for 10 minutes, so a
  repeated request answers what the first one did.
  """
  @spec idem_put(term(), term()) :: :ok
  def idem_put(key, value) do
    :ets.insert(@idem, {{scope(), key}, value, now_ms() + @idem_ttl_ms})
    :ok
  end

  @doc """
  The value kept under `key`, or nil once 10 minutes have passed by
  `now_ms`, monotonic milliseconds.
  """
  @spec idem_get(term(), integer()) :: term() | nil
  def idem_get(key, now \\ now_ms()) do
    case safe_lookup(@idem, {scope(), key}) do
      [{_key, value, expires}] when expires > now -> value
      _missing_or_expired -> nil
    end
  end

  @doc false
  # Drops every idempotency key whose 10 minutes have passed by `now_ms`.
  @spec sweep(integer()) :: non_neg_integer()
  def sweep(now_ms \\ now_ms()),
    do: :ets.select_delete(@idem, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now_ms}], [true]}])

  @impl GenServer
  def init(opts) do
    :ets.new(@fleet, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(@idem, [:named_table, :public, :set])
    # What `Ontic.Fleet.Served` keeps. Only that module reads and writes it.
    :ets.new(:ontic_fleet_served, [:named_table, :public, :set, read_concurrency: true])
    # What `OnticWeb.Peer.ShownFiles` keeps. Only that module reads and writes it.
    :ets.new(:ontic_shown_files, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(@pages, [:named_table, :public, :set, read_concurrency: true])
    schedule_sweep()

    if Keyword.get(opts, :load, false),
      do: {:ok, nil, {:continue, :load}},
      else: {:ok, nil}
  end

  @impl GenServer
  def handle_continue(:load, state) do
    case Ontic.Instances.load_peers() do
      {:ok, _peers} -> Ontic.Fleet.KeptAnswers.load()
      {:error, reason} -> Logger.warning("Could not load peers.json: #{reason}")
    end

    {:noreply, state}
  rescue
    error ->
      Logger.warning("Could not load peers.json: #{Exception.message(error)}")
      {:noreply, state}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)

  # Outside tests async_owner/0 is always nil, so every entry sits under :global.
  defp scope, do: Ontic.Env.async_owner() || :global

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp safe_lookup(table, key) do
    :ets.lookup(table, key)
  rescue
    ArgumentError -> []
  end

  defp safe_match(table, pattern) do
    :ets.match(table, pattern)
  rescue
    ArgumentError -> []
  end
end
