defmodule Ontic.Events.Linked do
  @moduledoc """
  Events for a place on another machine than the one with the login (ontic.events.linked). This
  module holds both ends and all that goes over the link between them.

  The subscription lives on the machine of its place. Every minute that machine asks the one
  with the login (`page/2`): these are my wishes, these events I have, what else is there? A
  wish is an id that says nothing, kinds and resources. Words, people and threads of a filter
  stay with the place and are looked for there.

  The machine with the login keeps the wishes and puts each event that fits one into
  `peer_event_outbox`, in the transaction that saves the page of the service. An event leaves
  the outbox when the other machine names it as one it has, and that list is saved there
  together with the events. So a lost answer or a restart on either side brings the same events
  once more, and their keys take them out. A machine that did not ask for two weeks loses its
  wishes and what waited for them.

  A **state** says how something stands now (ontic.events.states), so a newer one takes the place
  of one that still waits. It goes only to the machine that watches its project, which names with
  each wish the number of its ownership (`home_gen`), that of the watch (`wish_gen`) and the
  last state it took (`last_obs`).

  The question goes the way an agent's does (`Ontic.Fleet.AgentRpc`), only over a connection
  that is open already, from either side.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Events, Instances, Repo}
  alias Ontic.Events.{Filter, Home, Message, Outgoing, Source, Subscription, Wish}
  alias Ontic.Fleet.{AgentRpc, Served}
  alias Ontic.Jobs.EventPoll
  alias Ontic.Runtime.Profiles

  @batch 20
  @most_wishes 200
  @lost_days 14
  # A number that both databases and JSON keep exactly.
  @most_gen 9_007_199_254_740_992
  @wait_ms 10_000
  @look_ms 3_000
  @look_again_seconds 600
  @spoken ~w(kinds resources)
  @names ~w(kind resource subject actor url)
  # No agent asks these, so the request names none.
  @from %{agent: "events", session_id: "events"}

  @type domain :: :work | :personal
  @typedoc "Who asks for a filter. Only the watch of a project has a `home_gen`."
  @type asker :: %{
          required(:machine) => String.t(),
          required(:owner?) => boolean(),
          required(:home_gen) => pos_integer() | nil,
          optional(atom()) => term()
        }

  ## The machine of the place

  @doc """
  The logins that linked machines have connected for `domain`, each with its machine and the
  filters its service knows. A machine that cannot be asked has an `error` for the reader.
  """
  @spec available(domain()) :: [map()]
  def available(domain) do
    peers = peers(domain)

    peers
    |> Enum.map(&Task.Supervisor.async_nolink(Ontic.Search.Tasks, fn -> logins(&1, domain) end))
    |> Task.yield_many(timeout: @look_ms + 500, on_timeout: :kill_task)
    |> Enum.zip_with(peers, fn {_task, answer}, peer ->
      case answer do
        {:ok, {:ok, logins}} -> logins
        {:ok, {:error, why}} -> [%{machine: peer.name, error: why}]
        _late -> [%{machine: peer.name, error: "#{peer.name} did not answer in time."}]
      end
    end)
    |> List.flatten()
  end

  @doc "The logins that the machine `name` has connected for `domain`."
  @spec logins(String.t() | map(), domain()) :: {:ok, [map()]} | {:error, String.t()}
  def logins(name_or_peer, domain) do
    with {:ok, peer} <- peer(name_or_peer, domain),
         {:ok, %{"logins" => logins}} <- ask(peer, domain, :get, "/events", %{}, @look_ms) do
      {:ok,
       for %{"provider" => provider, "workspace" => workspace, "login" => login} = found <- logins,
           Enum.all?([provider, workspace, login], &is_binary/1) do
         %{
           machine: peer.name,
           provider: provider,
           workspace: workspace,
           login: login,
           direct: found["direct"] == true,
           filters: for(field <- List.wrap(found["filters"]), field in Filter.fields(), do: field)
         }
       end}
    else
      {:ok, _other} -> {:error, "The other machine gave an answer Ontic does not understand."}
      {:error, _why} = error -> error
    end
  end

  @doc """
  Asks the machine of `login`, one of `logins/2` or a source, whether it takes the kinds and
  resources of `filter`, for the owner or a session.
  """
  @spec check(map(), domain(), Filter.t(), String.t() | :owner) ::
          {:ok, Filter.t()} | {:error, String.t()}
  def check(login, domain, filter, by) do
    with {:ok, filter, _facts} <- ask_check(login, domain, filter, by, nil), do: {:ok, filter}
  end

  @doc "The same with what the service says of it, for the watch with the number `home_gen` too."
  @spec ask_check(map(), domain(), Filter.t(), String.t() | :owner, pos_integer() | nil) ::
          {:ok, Filter.t(), map()} | {:error, String.t()}
  def ask_check(login, domain, filter, by, home_gen) do
    {spoken, own} = Map.split(filter, @spoken)
    params = %{"filter" => spoken, "owner" => by == :owner, "home_gen" => home_gen}
    params = login |> named() |> Map.merge(params)

    with {:ok, peer} <- peer(login.machine, domain),
         {:ok, %{"filter" => %{} = taken} = answer} <-
           ask(peer, domain, :post, "/events/check", params, @wait_ms),
         {:ok, taken} <- Filter.new(taken, @spoken) do
      {:ok, Map.merge(own, taken), Map.delete(answer, "filter")}
    else
      {:ok, _other} -> {:error, "#{login.machine} gave an answer Ontic does not understand."}
      {:error, _why} = error -> error
    end
  end

  @doc "The same for the watch of a project, under the number of its ownership."
  @spec check_watch(map(), Filter.t(), pos_integer()) :: {:ok, Filter.t()} | {:error, String.t()}
  def check_watch(login, filter, home_gen) do
    with {:ok, filter, _facts} <- ask_check(login, :work, filter, :owner, home_gen),
         do: {:ok, filter}
  end

  @doc """
  What the machine of `source` has for `subscriptions`, as a page of an adapter
  (`c:Ontic.Events.Provider.read/3`). Its events name their `wishes`, and `ready` holds those
  that are past their silent start there, and `echoes` how many own posts each heard.
  `{:kept, machine, login}` says that another machine keeps the login now, and that nothing
  waits at this one any more (`Ontic.Events.Home`).
  """
  @spec page(Source.t(), [Subscription.t()]) ::
          {:ok, map()} | {:kept, String.t(), String.t()} | {:error, String.t()}
  def page(%Source{} = source, subscriptions) do
    watches = Ontic.Sentry.watches(subscriptions)

    params =
      source
      |> named()
      |> Map.merge(%{
        "wishes" => for(s <- subscriptions, do: wish(s, watches[s.id], source)),
        "have" => source.cursor["have"] || []
      })

    with {:ok, peer} <- peer(source.machine, source.domain),
         {:ok, %{"events" => rows, "ready" => ready} = answer}
         when is_list(rows) and is_list(ready) <-
           ask(peer, source.domain, :post, "/events/read", params, @wait_ms) do
      {:ok,
       %{
         events: for(row <- rows, %{wishes: _} = event <- event(row), do: event),
         states:
           for(%{"obs" => obs, "wish_gen" => _} = row when is_integer(obs) <- rows, do: row),
         cursor: %{"have" => for(%{"id" => id} when is_binary(id) <- rows, do: id)},
         more?: answer["more"] == true and rows != [],
         trouble: if(is_binary(answer["error"]), do: answer["error"]),
         ready: ready,
         echoes: if(is_map(answer["echoes"]), do: answer["echoes"], else: %{})
       }}
    else
      {:ok, %{"kept_by" => "" <> _ = machine, "login" => "" <> _ = login}} ->
        {:kept, machine, login}

      {:ok, _other} ->
        {:error, "#{source.machine} gave an answer Ontic does not understand."}

      {:error, _why} = error ->
        error
    end
  end

  @doc "Tells the machine of `source` that nobody here wants anything of it any more."
  @spec leave(Source.t()) :: :ok | {:error, String.t()}
  def leave(%Source{} = source) do
    with {done, _, _} when done == :kept <- page(source, []) do
      :ok
    else
      {:ok, _page} -> :ok
      {:error, _why} = error -> error
    end
  end

  # A login that is here is only kept there, so that machine need not know of a crossing.
  defp wish(subscription, watch, source) do
    wish = %{
      "id" => subscription.wish_id,
      "filter" => Map.take(subscription.filter, @spoken),
      "owner" => subscription.created_by_session_id == nil,
      "crossing" => subscription.crossing and not Home.given_here?(source),
      "text" => source.outside_text or Map.has_key?(subscription.filter, "text_any")
    }

    if watch,
      do:
        Map.merge(wish, %{
          "text" => false,
          "home_gen" => watch.home_gen,
          "wish_gen" => watch.wish_gen,
          "last_obs" => watch.last_obs
        }),
      else: wish
  end

  @doc """
  The event of a `row` that another machine wrote, in a list. One that is not whole gives none and
  still counts as had.
  """
  @spec event(map()) :: [map()]
  def event(%{"key" => "" <> _ = key, "at" => "" <> _ = at} = row) do
    names = for name <- @names, value = row[name], do: {String.to_existing_atom(name), value}

    with {:ok, at, _offset} <- DateTime.from_iso8601(at),
         true <- Enum.all?(names, fn {_name, value} -> is_binary(value) end),
         true <- is_binary(row["kind"]) and (row["text"] == nil or is_binary(row["text"])) do
      event = %{
        key: key,
        at: %{at | microsecond: {elem(at.microsecond, 0), 6}},
        outside?: row["outside"] != false,
        direct?: row["direct"] == true,
        echo?: row["echo"] == true,
        asked_only?: row["asked_only"] == true,
        withheld?: row["withheld"] == true,
        places: List.wrap(row["places"]),
        text: row["text"]
      }

      wishes = with [_ | _] = wishes <- row["wishes"], do: %{wishes: wishes}, else: (_none -> %{})
      [event |> Map.merge(wishes) |> Map.merge(Map.new(names))]
    else
      _not_whole -> []
    end
  end

  def event(_row), do: []

  @doc "Whether the link to the machine `name` serves work and personal, as this machine lists it."
  @spec serves_both?(String.t()) :: boolean()
  def serves_both?(name) do
    case AgentRpc.peer(name) do
      {:ok, %{allowed_domains: domains}} -> [:work, :personal] -- domains == []
      {:error, _not_linked} -> false
    end
  end

  @doc "The name under which the source of a linked machine's login is kept here."
  @spec kept_login(String.t(), String.t()) :: String.t()
  def kept_login(login, machine), do: "#{login} on #{machine}"

  @doc "The login of `source` as its own machine names it."
  @spec login(Source.t()) :: String.t()
  def login(%Source{machine: "", login: login}), do: login

  def login(%Source{machine: machine, login: login}),
    do: String.replace_suffix(login, " on #{machine}", "")

  defp named(%Source{} = source),
    do: named(%{provider: source.provider, workspace: source.workspace, login: login(source)})

  defp named(%{provider: provider, workspace: workspace, login: login}),
    do: %{"provider" => provider, "workspace" => workspace, "login" => login}

  defp peers(domain) do
    case Instances.read_peers() do
      {:ok, %{peers: peers}} ->
        for peer <- peers,
            domain in Served.both(peer.name, peer.allowed_domains),
            peer.enabled or Instances.connects?(peer),
            do: peer

      {:error, _why} ->
        []
    end
  end

  @doc """
  The linked machine of that name, when its link here serves `domain`. The link counts on both
  sides: here for what may come in, there for what may go out.
  """
  @spec peer(String.t() | map(), domain()) :: {:ok, map()} | {:error, String.t()}
  def peer(name, domain) when is_binary(name) do
    with {:ok, peer} <- AgentRpc.peer(name), do: peer(peer, domain)
  end

  def peer(%{allowed_domains: domains, name: name} = peer, domain) do
    if domain in domains,
      do: {:ok, peer},
      else: {:error, "The link to #{name} is not for #{domain}."}
  end

  @doc """
  Posts `params` to the machine `name`. An error has its kind before its words, `:offline`,
  `:late`, `:outdated` or `:refused`.
  """
  @spec request(String.t(), domain(), String.t(), map(), pos_integer()) ::
          {:ok, map()} | {:error, atom(), String.t()}
  def request(name, domain, path, params, wait_ms) do
    case peer(name, domain) do
      {:ok, peer} -> try_ask(peer, domain, :post, path, params, wait_ms)
      {:error, why} -> {:error, :refused, why}
    end
  end

  defp ask(peer, domain, method, path, params, wait_ms) do
    with {:error, _kind, why} <- try_ask(peer, domain, method, path, params, wait_ms),
         do: {:error, why}
  end

  # copy: agent
  defp try_ask(peer, domain, method, path, params, wait_ms) do
    opts = [open_only: true, receive_ms: wait_ms]

    case AgentRpc.request(peer, domain, method, path, params, @from, opts) do
      {:ok, answer} ->
        {:ok, answer}

      {:error, :offline} ->
        {:error, :offline, away(peer.name)}

      {:error, :late} ->
        {:error, :late, late(peer.name)}

      {:error, :outdated} ->
        {:error, :outdated, outdated(peer.name)}

      {:error, why} ->
        {:error, :refused, why}

      {:cross_domain, _domain} ->
        {:error, :refused, "The link to #{peer.name} is not for #{domain}."}
    end
  end

  defp outdated(name),
    do: "#{name} runs an Ontic that cannot tell other machines of events yet. Update it there."

  @doc "Whether `words`, the error of a source, say no more than that its machine `name` does not answer."
  @spec away?(String.t(), String.t()) :: boolean()
  def away?(name, words), do: words in [away(name), late(name)]

  defp away(name), do: "#{name} is away. What happens there waits for it."
  defp late(name), do: "#{name} did not answer in time."

  @doc "Whether there is a linked machine that could have a login. It reads the list of them alone."
  @spec linked?() :: boolean()
  def linked?, do: machines() != []

  @doc "The names of the linked machines that could have a login."
  @spec machines() :: [String.t()]
  def machines do
    if Profiles.native?(),
      do: [],
      else: Enum.uniq(for domain <- [:work, :personal], peer <- peers(domain), do: peer.name)
  end

  @doc """
  Whether a linked machine has shown a login to subscribe to. It answers from memory and looks
  again in the background, at most every ten minutes.
  """
  @spec offered?() :: boolean()
  def offered? do
    {offered?, asked} = :persistent_term.get(memory(), {false, nil})

    if not Profiles.native?() and (asked == nil or seconds() - asked >= @look_again_seconds) do
      :persistent_term.put(memory(), {offered?, seconds()})
      {:ok, _pid} = Task.start(fn -> look() end)
    end

    offered?
  end

  defp look do
    found? =
      Enum.any?([:work, :personal], fn d ->
        Enum.any?(available(d), &(not is_map_key(&1, :error)))
      end)

    if found?, do: :persistent_term.put(memory(), {true, seconds()})
  end

  defp seconds, do: System.monotonic_time(:second)
  defp memory, do: {__MODULE__, Ontic.Env.async_owner()}

  ## The machine with the login

  @doc "The logins that are connected here for `domain`, for a linked machine that asks."
  @spec tell_logins(domain()) :: map()
  def tell_logins(domain) do
    logins =
      for source <- Events.connected(), source.domain == domain, not source.given do
        source
        |> named()
        |> Map.merge(%{"filters" => Events.fields(source), "direct" => source.include_direct})
      end

    if domain == :work,
      do: %{"logins" => logins, "claims" => Ontic.Sentry.claims_boards()},
      else: %{"logins" => logins}
  end

  @doc """
  The claims board that each linked machine for work names for the Sentry organization `tenant`,
  by its remote and nil when it has none. An Ontic from before the watches has none.
  """
  @spec claims_boards(String.t()) :: [
          {String.t(), {:ok, String.t() | nil} | {:error, String.t()}}
        ]
  def claims_boards(tenant) do
    peers = peers(:work)

    peers
    |> Enum.map(
      &Task.Supervisor.async_nolink(Ontic.Search.Tasks, fn ->
        ask(&1, :work, :get, "/events", %{}, @look_ms)
      end)
    )
    |> Task.yield_many(timeout: @look_ms + 500, on_timeout: :kill_task)
    |> Enum.zip_with(peers, fn
      {_task, {:ok, {:ok, %{"logins" => _} = answer}}}, peer ->
        claims = answer["claims"]
        {peer.name, {:ok, if(is_map(claims), do: claims[tenant])}}

      {_task, {:ok, {:error, why}}}, peer ->
        {peer.name, {:error, why}}

      _late, peer ->
        {peer.name, {:error, "#{peer.name} did not answer."}}
    end)
  end

  @doc """
  The kinds and resources of `params` as the service takes them, or why it refuses them to the
  machine `name`. That name is the connection's, never one of `params`.
  """
  @spec tell_check(String.t(), domain(), map()) :: {:ok, map()} | {:error, String.t()}
  def tell_check(name, domain, params) do
    asker = %{machine: name, owner?: params["owner"] == true, home_gen: gen(params["home_gen"])}

    with {:ok, source} <- source(domain, params),
         {:ok, filter, facts} <- Events.check_wish(source, params["filter"], @spoken, asker),
         do: {:ok, Map.put(facts, "filter", filter)}
  end

  @doc """
  Whether `asker` may have the states of `filter`: nobody holds their project in `places`, it
  holds it itself, or it comes with a higher number, which only a new owner has.
  """
  @spec held(map(), Filter.t(), asker()) :: :ok | {:error, String.t()}
  def held(places, filter, %{machine: name, home_gen: gen}) do
    case places[project(filter)] do
      nil -> :ok
      %{"home_gen" => held} when gen > held -> :ok
      %{"home_gen" => ^gen, "machine" => ^name} -> :ok
      %{"machine" => ^name} -> {:error, "#{name} watches that project under a newer number."}
      %{"machine" => other} -> {:error, "#{other} watches that project already."}
    end
  end

  # One machine watches a whole project, whatever environment or issue of it.
  defp project(%{"resources" => [resource]}), do: resource |> String.split("/") |> hd()

  defp gen(number) when is_integer(number) and number > 0 and number < @most_gen, do: number
  defp gen(_other), do: nil

  @doc """
  Takes the wishes of the machine `name` for one login and what it has, and answers what else
  waits for it.
  """
  @spec tell(String.t(), domain(), map()) :: {:ok, map()} | {:error, String.t()}
  def tell(name, domain, params) do
    with {:ok, %{given: false} = source} <- source(domain, params),
         {:ok, wishes} <- wishes(params["wishes"]) do
      {wishes, closed} = open_to(name, wishes)
      {known, new, refused} = new(source, name, wishes)
      {new, principal, unread} = bind(source, new)
      have = had(params)

      {:ok, answer} =
        Repo.transaction(fn ->
          Events.lock!()
          {wishes, taken} = hold!(source, name, known ++ new, principal)
          keep!(source, name, wishes, for(wish <- wishes, wish in new, do: wish))
          Repo.delete_all(from o in waiting(source.id, name), where: o.id in ^have)
          answer(source, name, refused || unread || taken || closed)
        end)

      {:ok, answer}
    else
      {:ok, %{given: true} = source} -> tell_rest(source, name, had(params))
      {:error, _why} = error -> error
    end
  end

  # Another machine keeps this login now. First goes what still waits here, then where to ask.
  defp tell_rest(source, name, have) do
    {:ok, answer} =
      Repo.transaction(fn ->
        Events.lock!()
        Repo.delete_all(from o in waiting(source.id, name), where: o.id in ^have)
        answer(source, name, nil)
      end)

    if answer["events"] == [],
      do: {:ok, %{"kept_by" => source.home, "login" => Home.login_there(source)}},
      else: {:ok, %{answer | "more" => true}}
  end

  defp had(params),
    do: for(id <- List.wrap(params["have"]), {:ok, id} <- [Ecto.UUID.cast(id)], do: id)

  defp source(domain, %{"provider" => provider, "workspace" => workspace, "login" => login}) do
    wanted = {provider, workspace, login, domain}

    case Enum.find(
           Events.connected(),
           &({&1.provider, &1.workspace, &1.login, &1.domain} == wanted)
         ) do
      nil -> {:error, not_connected()}
      source -> {:ok, source}
    end
  end

  defp source(_domain, _params), do: {:error, "Name the provider, workspace and login."}

  defp not_connected, do: "That login is not connected on #{Instances.name()}."

  defp wishes(list) when is_list(list) and length(list) <= @most_wishes do
    wishes =
      for %{"id" => id, "filter" => %{} = filter} = wish <- list,
          {:ok, id} <- [Ecto.UUID.cast(id)],
          do:
            Map.merge(numbers(wish), %{
              wish: id,
              filter: filter,
              owner?: wish["owner"] == true,
              crossing?: wish["crossing"] == true
            })

    if length(wishes) == length(list),
      do: {:ok, Enum.uniq_by(wishes, & &1.wish)},
      else: {:error, "A wish needs an id and a filter."}
  end

  defp wishes(_other), do: {:error, "Send the wishes as a list of at most #{@most_wishes}."}

  # Work for a personal place there goes only over a link that serves both, on this side too.
  defp open_to(name, wishes) do
    {crossing, others} = Enum.split_with(wishes, & &1.crossing?)

    if crossing == [] or serves_both?(name),
      do: {wishes, nil},
      else:
        {others,
         "The link from #{Instances.name()} is for work alone, so no personal place hears it."}
  end

  # A watch has both numbers, and never gets text. Without one of them it is none.
  defp numbers(wish) do
    case {gen(wish["home_gen"]), gen(wish["wish_gen"])} do
      {home, gen} when home != nil and gen != nil ->
        %{home_gen: home, wish_gen: gen, last_obs: gen(wish["last_obs"]) || 0, text: false}

      _none ->
        %{home_gen: nil, wish_gen: nil, last_obs: 0, text: wish["text"] == true}
    end
  end

  # An adapter may ask its service, so this comes before the transaction.
  defp new(source, name, wishes) do
    rows = Map.new(Repo.all(of(source.id, name)), &{{&1.wish, &1.wish_gen}, &1.filter})

    Enum.reduce(wishes, {[], [], nil}, fn wish, {known, new, refused} ->
      with nil <- rows[{wish.wish, wish.wish_gen}],
           {:ok, filter, _facts} <-
             Events.check_wish(source, wish.filter, @spoken, Map.put(wish, :machine, name)) do
        {known, [%{wish | filter: filter} | new], refused}
      else
        {:error, why} -> {known, new, why}
        filter -> {[%{wish | filter: filter} | known], new, refused}
      end
    end)
  end

  # The first watch on a login notes whose it is. Only the owner changes that, by turning the login
  # off and on (`Events.disconnect/1`).
  defp bind(%{principal_id: nil} = source, new) do
    if Enum.any?(new, & &1.home_gen) do
      case Events.principal(source) do
        {:ok, id} -> {new, id, nil}
        {:error, why} -> {Enum.reject(new, & &1.home_gen), nil, why}
      end
    else
      {new, nil, nil}
    end
  end

  defp bind(_source, new), do: {new, nil, nil}

  @doc """
  Notes that this machine itself watches the project of `filter` on its own `source`, whose login
  is `principal`, in the transaction that saves the watch.
  """
  @spec hold_here!(Source.t(), Filter.t(), map(), String.t()) :: :ok | {:error, String.t()}
  def hold_here!(source, filter, %{home_gen: _, last_obs: _} = numbers, principal) do
    case hold!(source, Instances.name(), [Map.put(numbers, :filter, filter)], principal) do
      {[_held], nil} -> :ok
      {[], why} -> {:error, why}
    end
  end

  # Which machine watches a project is written here and outlives the wishes. The counter of a
  # reader that came back from a backup goes on where the other machine is.
  defp hold!(source, name, wishes, principal) do
    if Enum.any?(wishes, & &1.home_gen) do
      source = Repo.get!(Source, source.id)
      # The login can be turned off since this question began. The next one binds it anew.
      principal = if source.connected, do: source.principal_id || principal

      {kept, places, why} =
        Enum.reduce(wishes, {[], source.places, nil}, fn
          %{home_gen: nil} = wish, {kept, places, why} ->
            {[wish | kept], places, why}

          _wish, {kept, places, _why} when principal == nil ->
            {kept, places, not_connected()}

          wish, {kept, places, why} ->
            case held(places, wish.filter, Map.put(wish, :machine, name)) do
              :ok ->
                holder = %{"machine" => name, "home_gen" => wish.home_gen}
                {[wish | kept], Map.put(places, project(wish.filter), holder), why}

              {:error, why} ->
                {kept, places, why}
            end
        end)

      obs = wishes |> Enum.map(& &1.last_obs) |> Enum.max() |> max(source.obs)
      set = [places: places, obs: obs, principal_id: principal]
      Repo.update_all(from(s in Source, where: s.id == ^source.id), set: set)
      lose!(source, places)
      {kept, why}
    else
      {wishes, nil}
    end
  end

  # The machine that held a project before gets nothing more of it.
  defp lose!(source, places) do
    moved =
      for {project, %{"machine" => old}} <- source.places,
          places[project]["machine"] != old,
          do: {project, old}

    ids =
      for %{wish_gen: gen} = wish when gen != nil <- wished(source.id),
          moved != [] and {project(wish.filter), wish.machine} in moved,
          do: wish.id

    Repo.delete_all(from w in Wish, where: w.id in ^ids)
  end

  defp keep!(source, name, wishes, new) do
    now = DateTime.utc_now()
    wanted = Enum.map(wishes, & &1.wish)
    {gone, _} = Repo.delete_all(from w in of(source.id, name), where: w.wish not in ^wanted)
    Repo.update_all(of(source.id, name), set: [asked_at: now])

    # The owner of the place can turn its text on and off while a wish stays.
    for {text?, wishes} <- Enum.group_by(wishes, & &1.text, & &1.wish) do
      Repo.update_all(
        from(w in of(source.id, name), where: w.wish in ^wishes and w.text != ^text?),
        set: [text: text?]
      )
    end

    # A watch that began anew under the same id starts again.
    anew = for %{wish_gen: gen} = wish when gen != nil <- new, do: wish.wish
    Repo.delete_all(from w in of(source.id, name), where: w.wish in ^anew)
    heard = heard(source.id, Enum.map(new, & &1.wish) -- anew)

    # One for states always starts, since its first state is the baseline.
    for wish <- new do
      status = if wish.wish in heard, do: :active, else: :starting
      wish = Map.drop(wish, [:owner?, :crossing?, :last_obs])
      take!(source.id, name, Map.put(wish, :status, status))
    end

    if new != [], do: EventPoll.now(source.id)
    if gone > 0, do: Events.unwanted(source.id)
    if new != [] or gone > 0, do: Events.changed(source.id)
  end

  # A subscription keeps its wish when its thread moves to another machine. While the old one is
  # still heard here, the new one goes on from it and needs no silent start.
  defp heard(_source_id, []), do: []

  defp heard(source_id, ids) do
    here =
      from s in Subscription,
        where: s.source_id == ^source_id and s.wish_id in ^ids and s.status == :active,
        select: s.wish_id

    there =
      from w in Wish,
        where: w.source_id == ^source_id and w.wish in ^ids and w.status == :active,
        select: w.wish

    Repo.all(here) ++ Repo.all(there)
  end

  @doc """
  Keeps a wish of the machine `name` for source `id`, unless it is known: its `wish`, `filter`,
  `text` and `status`.
  """
  @spec take!(String.t(), String.t(), map()) :: :ok
  def take!(id, name, wish) do
    row = Map.merge(wish, %{source_id: id, machine: name, asked_at: DateTime.utc_now()})
    Repo.insert!(struct!(Wish, row), on_conflict: :nothing)
    :ok
  end

  @doc "The part of `filter` that the machine with the login may know."
  @spec spoken(Filter.t()) :: Filter.t()
  def spoken(filter), do: Map.take(filter, @spoken)

  # An event whose wishes are all gone reaches nobody, so it goes too.
  defp answer(source, name, refused) do
    wishes = Repo.all(of(source.id, name))
    ids = MapSet.new(wishes, &{&1.wish, &1.wish_gen})
    texts = for wish <- wishes, wish.text, do: wish.wish

    {live, dead} =
      from(o in waiting(source.id, name),
        order_by: [asc_nulls_first: o.event["obs"], asc: o.inserted_at],
        limit: ^(@batch * 5)
      )
      |> Repo.all()
      |> Enum.split_with(fn %{event: event} ->
        Enum.any?(event["wishes"], &({&1, event["wish_gen"]} in ids))
      end)

    Repo.delete_all(from o in Outgoing, where: o.id in ^Enum.map(dead, & &1.id))
    {now, later} = Enum.split(live, @batch)

    %{
      "events" => Enum.map(now, &row(&1, texts)),
      "more" => later != [] or length(live) + length(dead) == @batch * 5,
      "ready" => for(%{status: :active} = wish <- wishes, do: wish.wish),
      "echoes" => for(%{echoes: n} = wish when n > 0 <- wishes, into: %{}, do: {wish.wish, n}),
      "error" => refused || Repo.reload!(source).error
    }
  end

  @doc "The `rows` that wait here for the machine `name`, as they go over the link."
  @spec rows([Outgoing.t()], Source.t(), String.t()) :: [map()]
  def rows(rows, source, name) do
    texts = for %{text: true} = wish <- Repo.all(of(source.id, name)), do: wish.wish
    Enum.map(rows, &row(&1, texts))
  end

  # Of an author from outside the text goes only to a place that looks for words in it or tells it.
  defp row(%Outgoing{id: id, event: event}, texts) do
    event = Map.put(event, "id", id)

    if event["outside"] == true and not Message.unread?(event["text"]) and
         not Enum.any?(event["wishes"], &(&1 in texts)),
       do: Map.delete(event, "text"),
       else: event
  end

  defp of(source_id, name),
    do: from(w in Wish, where: w.source_id == ^source_id and w.machine == ^name)

  defp waiting(source_id, name),
    do: from(o in Outgoing, where: o.source_id == ^source_id and o.machine == ^name)

  ## What `Ontic.Events` asks as it reads a source here

  @doc "Whether another machine wishes for something of source `id`."
  @spec wanted?(String.t()) :: boolean()
  def wanted?(id), do: Repo.exists?(from w in Wish, where: w.source_id == ^id)

  @doc "The wishes of other machines for source `id`."
  @spec wished(String.t()) :: [Wish.t()]
  def wished(id), do: Repo.all(from w in Wish, where: w.source_id == ^id)

  @doc "The machines that wish for something of each source of `ids`, with how many wishes."
  @spec listeners([String.t()]) :: %{String.t() => [{String.t(), pos_integer()}]}
  def listeners(ids) do
    from(w in Wish,
      where: w.source_id in ^ids,
      group_by: [w.source_id, w.machine],
      order_by: w.machine,
      select: {w.source_id, w.machine, count(w.id)}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_id, machine, count} -> {machine, count} end)
  end

  @doc "Counts for `wishes` the posts of the login itself, which go to nobody."
  @spec echoed!([Wish.t()], [map()]) :: :ok
  def echoed!(wishes, posts) do
    for w <- wishes,
        w.status == :active,
        n = Enum.count(posts, &Filter.match?(w.filter, &1)),
        n > 0,
        do: Repo.update_all(from(x in Wish, where: x.id == ^w.id), inc: [echoes: n])

    :ok
  end

  @doc "Whether the machine with a login knows all of `filter`, so that its count is exact."
  @spec spoken?(Filter.t()) :: boolean()
  def spoken?(filter), do: Map.keys(filter) -- @spoken == []

  @doc "The rows that `event` puts into the outbox for the `wishes` that are past their start."
  @spec outgoing([Wish.t()], map(), (boolean() -> map())) :: [map()]
  def outgoing(wishes, event, kept) do
    fitting = for w <- wishes, w.status == :active, Filter.match?(w.filter, event), do: w

    for {machine, wishes} <- Enum.group_by(fitting, & &1.machine) do
      kept = kept.(Enum.any?(wishes, & &1.text))

      %{
        machine: machine,
        event:
          kept
          |> Map.new(fn {field, value} -> {to_string(field), value} end)
          |> Map.merge(%{
            "key" => event.key,
            "at" => DateTime.to_iso8601(event.at),
            "direct" => event[:direct?] == true,
            "withheld" => event[:withheld?] == true,
            "places" => event[:places] || [],
            "wishes" => Enum.map(wishes, & &1.wish)
          })
      }
    end
  end

  @doc "Saves `rows` of `outgoing/3` for source `id`, in the transaction of its page."
  @spec put!(String.t(), [map()]) :: :ok
  def put!(_id, []), do: :ok

  def put!(id, rows) do
    base = %{source_id: id, inserted_at: DateTime.utc_now()}

    Repo.insert_all(
      Outgoing,
      Enum.map(rows, &(base |> Map.put(:id, Ecto.UUID.generate(version: 7)) |> Map.merge(&1)))
    )

    :ok
  end

  @doc """
  Puts `states` of a page of source `id` into the outbox, in the transaction of that page. Each
  gets the next number of the source and takes the place of the one that waits for the same
  subject, which passes on that its issue came back. The first `place.state` of a wish is
  `initial`. Nothing takes its place, so what comes while the other machine sleeps is never
  counted into it.

  `own` are the watches of this machine itself, in the form of a wish. What is for them is not
  kept but answered, as rows of `page/2`.
  """
  @spec put_states!(String.t(), [Ontic.Events.Provider.state()], [map()]) :: [map()]
  def put_states!(id, states, own \\ [])
  def put_states!(_id, [], _own), do: []

  def put_states!(id, states, own) do
    here = Instances.name()
    wishes = for(%{wish_gen: gen} = wish when gen != nil <- wished(id), do: wish) ++ own
    started = for wish <- wishes, wish.status == :active, into: MapSet.new(), do: wish.id
    obs = Repo.one!(from s in Source, where: s.id == ^id, select: s.obs)

    {rows, now_started, last} =
      for state <- states,
          wish <- wishes,
          state.kind in wish.filter["kinds"] and state.resource in wish.filter["resources"],
          reduce: {%{}, started, obs} do
        {rows, started, obs} ->
          case turn(state, wish, wish.id in started) do
            :not_yet ->
              {rows, started, obs}

            subject ->
              event = state_row(state, wish, subject, obs + 1)
              rows = Map.update(rows, spot(wish.machine, event), event, &sticky(event, &1))
              {rows, MapSet.put(started, wish.id), obs + 1}
          end
      end

    {ours, rows} = Enum.split_with(rows, fn {spot, _event} -> elem(spot, 0) == here end)

    if last > obs do
      waiting = waiting_states(id)
      gone = for {spot, _event} <- rows, {row_id, _old} <- waiting[spot] || [], do: row_id
      Repo.delete_all(from o in Outgoing, where: o.id in ^gone)

      put!(
        id,
        for {{machine, _, _, _, _} = spot, event} <- rows do
          olds = for {_id, old} <- waiting[spot] || [], do: old
          %{machine: machine, event: Enum.reduce(olds, event, &sticky(&2, &1))}
        end
      )

      Repo.update_all(from(s in Source, where: s.id == ^id), set: [obs: last])
      start!(MapSet.to_list(MapSet.difference(now_started, started)))
    end

    for {_spot, event} <- ours, do: event
  end

  # The place comes first. An issue before it is part of that first state.
  defp turn(state, _wish, true), do: state.subject
  defp turn(%{kind: "place.state"}, wish, false), do: "baseline:#{wish.wish_gen}"

  defp turn(state, %{filter: %{"kinds" => [kind]}}, false) when kind == state.kind,
    do: state.subject

  defp turn(_state, _wish, false), do: :not_yet

  defp state_row(state, wish, subject, obs) do
    %{
      "kind" => state.kind,
      "resource" => state.resource,
      "subject" => subject,
      "facts" => state.facts,
      "initial" => String.starts_with?(subject, "baseline:"),
      "wishes" => [wish.wish],
      "wish_gen" => wish.wish_gen,
      "obs" => obs
    }
  end

  defp spot(machine, event),
    do: {machine, event["kind"], event["resource"], event["subject"], event["wish_gen"]}

  defp waiting_states(id) do
    rows = Repo.all(from o in Outgoing, where: o.source_id == ^id and not is_nil(o.event["obs"]))

    rows
    |> Enum.reject(& &1.event["initial"])
    |> Enum.group_by(&spot(&1.machine, &1.event), &{&1.id, &1.event})
  end

  # An issue that came back and was resolved again while the other machine slept is still told.
  defp sticky(event, %{"facts" => %{"regressed" => true}}),
    do: put_in(event["facts"]["regressed"], true)

  defp sticky(event, _old), do: event

  @doc "The `wishes` have heard a whole read now."
  @spec start!([String.t()]) :: boolean()
  def start!([]), do: false

  def start!(ids) do
    {count, _} =
      Repo.update_all(from(w in Wish, where: w.id in ^ids and w.status == :starting),
        set: [status: :active]
      )

    count > 0
  end

  @doc "Forgets the wishes for source `id` whose filter `gone?` names, and what waits for them alone."
  @spec forget(String.t(), (Filter.t() -> boolean())) :: :ok
  def forget(id, gone?) do
    ids = for wish <- wished(id), gone?.(wish.filter), do: wish.wish
    waiting = Repo.all(from o in Outgoing, where: o.source_id == ^id)
    dead = for o <- waiting, o.event["wishes"] -- ids == [], do: o.id
    Repo.delete_all(from w in Wish, where: w.source_id == ^id and w.wish in ^ids)
    Repo.delete_all(from o in Outgoing, where: o.id in ^dead)
    :ok
  end

  @doc "Source `id` is not read any more, so no machine hears of it."
  @spec forget(String.t()) :: :ok
  def forget(id) do
    Repo.delete_all(from w in Wish, where: w.source_id == ^id)
    Repo.delete_all(from o in Outgoing, where: o.source_id == ^id)
    :ok
  end

  @doc "Forgets machines that did not ask for two weeks, and what waited for them."
  @spec prune() :: :ok
  def prune do
    old = DateTime.add(DateTime.utc_now(), -@lost_days, :day)
    Repo.delete_all(from w in Wish, where: w.asked_at < ^old)

    wished =
      from w in Wish,
        where:
          w.source_id == parent_as(:outgoing).source_id and
            w.machine == parent_as(:outgoing).machine

    Repo.delete_all(from o in Outgoing, as: :outgoing, where: not exists(wished))
    :ok
  end
end
