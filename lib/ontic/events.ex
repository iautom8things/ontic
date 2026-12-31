defmodule Ontic.Events do
  @moduledoc """
  Subscriptions to events of other services (ontic.events). A chat, thread or worker says what
  it wants to hear of a source. Ontic reads the source, however many want it, and keeps which
  event each of them wanted.

  With no subscription nothing runs: no process, no timer and no job (`Ontic.Jobs.EventPoll`).
  The adapters are `providers` of `config :ontic, Ontic.Events`, name to module.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Attention, Identity, Repo, Secrets, Sentry, ThreadGroups, Threads, Watches}
  alias Ontic.Events.{Deliveries, Delivery, Filter, Home, Lead, Linked, Match, Record}
  alias Ontic.Events.{Source, Subscription}
  alias Ontic.Jobs.EventPoll
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Onward

  @heard [:starting, :active]
  @open [:paused | @heard]
  @lock "ontic_events"
  @keep_days 7
  @failing_after 10
  @text_bytes 1_500
  # What a linked machine looks for words in. Twenty of them fit into one answer.
  @linked_text_bytes 4_000
  @name_bytes 200

  @topic "events"
  @listed_matches 50

  ## Listing

  @doc "Where `{:events_changed, source_id}` says that something of that source changed."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc "Says on `topic/0` that something of source `id` changed, once it is saved."
  @spec changed(String.t()) :: :ok
  def changed(id) do
    topic = topic()

    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:events_changed, id})
    end)
  end

  @doc """
  Whether anything was ever subscribed to here. The sidebar of every page asks, so the answer is
  in memory: `warm/0` reads it as Ontic starts, and the first source sets it.
  """
  @spec used?() :: boolean()
  def used?, do: :persistent_term.get(used_key(), false)

  @doc "Whether the pages show subscriptions: a service can be connected, or one was."
  @spec shown?() :: boolean()
  def shown?, do: offered?() or used?()

  @doc "Reads what `used?/0` and `offered?/0` answer."
  @spec warm() :: :ok
  def warm do
    # The answer to a session's list of tools is there by the time one asks.
    offered?()
    if Repo.exists?(Source), do: used!(), else: :ok
  end

  @doc false
  def used!, do: if(used?(), do: :ok, else: :persistent_term.put(used_key(), true))
  defp used_key, do: {__MODULE__, :used, Ontic.Env.async_owner()}

  @doc "What a person reads for `kind`, in the words of the service's adapter, else `kind` itself."
  @spec kind_words(String.t(), String.t()) :: String.t()
  def kind_words(provider, kind) do
    with %{^provider => module} <- providers(),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :kind_words, 1),
         "" <> _ = words <- module.kind_words(kind),
         do: words,
         else: (_none -> kind)
  end

  @doc "Every open subscription with its source, then those that ended in the last week, newest first."
  @spec list() :: [Subscription.t()]
  def list do
    week = DateTime.add(DateTime.utc_now(), -@keep_days, :day)

    from(s in Subscription,
      where: s.status in ^@open or s.ended_at > ^week,
      order_by: [desc: s.inserted_at],
      preload: :source
    )
    |> Repo.all()
    |> Enum.sort_by(&(&1.status == :ended))
  end

  @doc "The domain of each open subscription, for their number."
  @spec open_domains() :: [:work | :personal]
  def open_domains do
    Repo.all(
      from s in Subscription,
        join: source in assoc(s, :source),
        where: s.status in ^@open,
        select: source.domain
    )
  end

  @doc """
  What each of the subscriptions `ids` heard: when the last match came, how many came since
  `since`, and its last delivery.
  """
  @spec heard_of([String.t()], DateTime.t()) :: %{
          String.t() => %{
            last: DateTime.t() | nil,
            since: integer(),
            delivery: Delivery.t() | nil
          }
        }
  def heard_of(ids, since) do
    matches =
      from(m in Match,
        where: m.subscription_id in ^ids,
        group_by: m.subscription_id,
        select:
          {m.subscription_id, type(max(m.inserted_at), :utc_datetime_usec),
           filter(count(m.id), m.inserted_at >= ^since)}
      )
      |> Repo.all()
      |> Map.new(fn {id, last, count} -> {id, {last, count}} end)

    newest =
      from d in Delivery,
        where: d.subscription_id in ^ids,
        group_by: d.subscription_id,
        select: %{subscription_id: d.subscription_id, at: max(d.inserted_at)}

    deliveries =
      from(d in Delivery,
        join: n in subquery(newest),
        on: n.subscription_id == d.subscription_id and n.at == d.inserted_at
      )
      |> Repo.all()
      |> Map.new(&{&1.subscription_id, &1})

    Map.new(ids, fn id ->
      {last, count} = matches[id] || {nil, 0}
      {id, %{last: last, since: count, delivery: deliveries[id]}}
    end)
  end

  @doc """
  The newest events that subscription `id` matched, each with what became of it and the turn that
  read it, when there is one.
  """
  @spec matches(String.t()) :: [
          %{match: Match.t(), turn: %{session_id: String.t(), seq: pos_integer()} | nil}
        ]
  def matches(id) do
    from(m in Match,
      join: r in assoc(m, :record),
      left_join: d in assoc(m, :delivery),
      left_join: t in Turn,
      on: t.id == d.turn_id,
      where: m.subscription_id == ^id,
      order_by: [desc: r.at, desc: r.key],
      limit: @listed_matches,
      preload: [record: r, delivery: d],
      select: {m, t.session_id, t.seq}
    )
    |> Repo.all()
    |> Enum.map(fn {match, session_id, seq} ->
      %{match: match, turn: session_id && %{session_id: session_id, seq: seq}}
    end)
  end

  @doc """
  Every service of this Ontic by name, with the logins it has on this machine and whether each is
  connected. One that cannot be read now has an `error` for a person, and one that can, but not in
  full, a `note`. Without a workspace nobody can connect it yet. With no login `missing` says why
  and what helps. A connected login stays on the list while its service does not name it. An
  adapter may ask another program, so this can take seconds.
  """
  @spec services([:work | :personal]) :: [
          %{
            provider: String.t(),
            missing: Ontic.Events.Provider.missing() | nil,
            logins: [
              %{
                workspace: String.t() | nil,
                login: String.t(),
                domain: :work | :personal,
                source_id: String.t() | nil,
                home: String.t(),
                given: boolean(),
                error: String.t() | nil,
                note: String.t() | nil
              }
            ]
          }
        ]
  def services(domains \\ [:work, :personal]) do
    # One that is kept here for another machine is no login of this one.
    here = for source <- Lead.own(here()), source.domain in domains, do: source
    connected = Enum.group_by(here, & &1.provider)

    for {name, provider} <- Enum.sort(providers()) do
      named =
        for domain <- [:work, :personal],
            domain in domains,
            account <- provider.accounts(domain),
            do: Map.merge(%{error: nil, domain: domain}, account)

      missing = if named == [], do: missing(provider, domains)
      %{provider: name, missing: missing, logins: logins(named, connected[name] || [], missing)}
    end
  end

  defp missing(provider, domains) do
    missing =
      if Code.ensure_loaded?(provider) and function_exported?(provider, :missing, 0),
        do: provider.missing()

    # Asked for one domain, "there is none at all" would tell of the other.
    if length(domains) == 2 or match?({:failing, _words}, missing), do: missing
  end

  defp missing_words({_kind, words}), do: words
  defp missing_words(nil), do: nil

  # A login that needs a sign-in may come without its workspace. Its error then stands at the
  # connected one, which is known.
  defp logins(named, connected, missing) do
    full = &{&1.workspace, &1.login, &1.domain}
    short = &{&1.login, &1.domain}
    {unknown, known} = Enum.split_with(named, &is_nil(&1.workspace))
    on = Map.new(connected, &{full.(&1), &1})
    away = Enum.reject(connected, &(full.(&1) in Enum.map(known, full)))
    errors = Map.new(unknown, &{short.(&1), &1.error})
    new = Enum.reject(unknown, &(short.(&1) in Enum.map(away, short)))

    Enum.map(known, &login(&1, on[full.(&1)], &1.error)) ++
      Enum.map(away, fn login ->
        why = errors[short.(login)] || missing_words(missing) || "This login is not here now."
        login(login, login, why)
      end) ++
      Enum.map(new, &login(&1, nil, &1.error))
  end

  # `home` is the machine that keeps it, once the owner picked one, and `given` that it arrived.
  defp login(from, source, error) do
    %{
      workspace: from.workspace,
      login: from.login,
      domain: from.domain,
      source_id: source && source.id,
      home: if(source, do: source.home, else: ""),
      given: source != nil and source.given,
      error: error,
      note: Map.get(from, :note)
    }
  end

  @doc """
  What there is to choose from in `source`: its filter fields, its kinds of events and its
  places, such as projects. The lists can be incomplete or empty. It may ask the service.
  """
  @spec choices(Source.t()) :: %{
          fields: [String.t()],
          kinds: [String.t()],
          asked_kinds: %{String.t() => String.t()},
          resources: [String.t()],
          direct?: boolean(),
          places_help: String.t(),
          left_out: String.t() | nil
        }
  def choices(%Source{} = source) do
    provider = Map.fetch!(providers(), source.provider)
    account = Map.take(source, [:workspace, :login])
    has? = &(Code.ensure_loaded?(provider) and function_exported?(provider, &1, &2))

    resources =
      with true <- source.machine == "" and source.reader == "" and has?.(:resources, 1),
           {:ok, names} <- provider.resources(account) do
        names
      else
        _none -> []
      end

    %{
      fields: provider.fields(),
      kinds: if(has?.(:kinds, 0), do: provider.kinds(), else: []),
      asked_kinds: if(has?.(:asked_kinds, 0), do: provider.asked_kinds(), else: %{}),
      resources: resources,
      direct?: has_direct?(provider) and source.include_direct,
      places_help:
        if(has?.(:places_help, 0),
          do: provider.places_help(),
          else: "With none, every place counts."
        ),
      left_out: if(resources != [] and has?.(:left_out, 0), do: provider.left_out())
    }
  end

  @doc """
  The logins of linked machines to subscribe to, as sources that are not saved, and a sentence for
  each machine that could not be asked. It asks them, which can take seconds.
  """
  @spec linked_sources() :: %{sources: [Source.t()], away: [String.t()]}
  def linked_sources do
    known = Map.keys(providers())
    found = for d <- [:work, :personal], known != [], login <- Linked.available(d), do: {d, login}

    %{
      sources:
        for {domain, %{provider: name} = login} <- found, name in known do
          %Source{
            id: Enum.join([login.machine, name, login.workspace, login.login], "/"),
            provider: name,
            workspace: login.workspace,
            login: Linked.kept_login(login.login, login.machine),
            machine: login.machine,
            domain: domain,
            include_direct: login.direct
          }
        end,
      away: Enum.uniq(for {_domain, %{error: why}} <- found, do: why)
    }
  end

  ## Connect

  @doc """
  The logins among `services`, the answer of `services/0`, that can be read and are not connected,
  as sources that are not saved.
  """
  @spec off_here([map()]) :: [Source.t()]
  def off_here(services) do
    for %{provider: name, logins: logins} <- services,
        %{workspace: "" <> _, source_id: nil, error: nil} = login <- logins do
      id = Enum.join(["off", name, login.domain, login.workspace, login.login], "/")
      struct!(Source, [id: id] ++ key(name, login, login.domain))
    end
  end

  @doc "Connects one of `off_here/0`. Any other source stays as it is."
  @spec turn_on(Source.t()) :: Source.t()
  def turn_on(%Source{machine: "", connected: false} = source) do
    {:ok, source} = connect(source.provider, source, source.domain)
    source
  end

  def turn_on(source), do: source

  @doc "The logins of this machine that are connected, whose events can wake somebody."
  @spec connected() :: [Source.t()]
  def connected do
    known = Map.keys(providers())

    Repo.all(
      from s in Source,
        where: s.connected and s.machine == "" and s.provider in ^known,
        order_by: [s.provider, s.workspace, s.login, s.domain]
    )
  end

  @doc "Those of `connected/0` that are heard here. One that went back to its machine is heard there."
  @spec here() :: [Source.t()]
  def here, do: Enum.reject(connected(), &(&1.given and &1.reader != ""))

  @doc """
  Connects a login that `services/0` named, so that it can be subscribed to. Subscriptions from
  before go on, silently: nothing that happened meanwhile counts.
  """
  @spec connect(String.t(), map(), :work | :personal) :: {:ok, Source.t()}
  def connect(name, account, domain) do
    key = key(name, account, domain)

    Repo.transaction(fn ->
      Repo.advisory_lock!(@lock)

      case Repo.get_by(Source, key) do
        %Source{connected: true} = source ->
          Home.join(source)

        source ->
          source =
            Repo.insert_or_update!(
              Ecto.Changeset.change(source || struct!(Source, key), connected: true)
            )

          if wanted?(source.id), do: EventPoll.now(source.id)
          Repo.after_commit(&used!/0)
          changed(source.id)
          source
      end
    end)
  end

  @doc """
  Runs `fun`, which may wait for another machine, and answers what it does. It runs to its end
  also when the caller, a page that is closed meanwhile, does not.
  """
  @spec finish((-> answer)) :: answer when answer: term()
  def finish(fun),
    do: Ontic.Events.Tasks |> Task.Supervisor.async_nolink(fun) |> Task.await(:infinity)

  @doc "Reads nothing more of source `id`. Its subscriptions stay, and hear nothing until `connect/3`."
  @spec disconnect(String.t()) :: :ok
  def disconnect(id) do
    # Kept with other machines that have it, it is read on by those.
    if Home.leave(id) == :stays, do: changed(id), else: turn_off(id)
  end

  defp turn_off(id) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)
        hearing = from s in Subscription, where: s.source_id == ^id and s.status in ^@heard
        Deliveries.drop(Repo.all(from s in hearing, select: s.id), "disconnected")
        Repo.update_all(hearing, set: [status: :starting, updated_at: DateTime.utc_now()])
        Linked.forget(id)
        # Turned on again, the first watch notes anew whose login it is.
        off = [connected: false, principal_id: nil]
        Repo.update_all(from(s in Source, where: s.id == ^id), set: off)
        forget(id)
        changed(id)
      end)

    :ok
  end

  @doc """
  The sources whose agents may get text from outside authors: the connected logins of this
  machine, and those of linked ones that a place here listens to.
  """
  @spec told_here() :: [Source.t()]
  def told_here do
    listens = from s in Subscription, where: s.status in ^@open, select: s.source_id

    there =
      Repo.all(
        from s in Source,
          where: s.machine != "" and s.id in subquery(listens),
          order_by: [s.provider, s.workspace, s.login, s.domain]
      )

    here() ++ there
  end

  @doc """
  Lets the agents that listen to source `id` get what authors from outside wrote, or the facts and
  the link alone. It counts from the next message on, also for what waits.
  """
  @spec tell_outside_text(String.t(), boolean()) :: :ok
  def tell_outside_text(id, tell?) do
    Repo.update_all(from(s in Source, where: s.id == ^id),
      set: [outside_text: tell?, updated_at: DateTime.utc_now()]
    )

    changed(id)
  end

  @doc "Whether the service of `source` has direct messages, which the owner can include."
  @spec direct?(Source.t()) :: boolean()
  def direct?(source) do
    module = providers()[source.provider]
    source.machine == "" and module != nil and has_direct?(module)
  end

  defp has_direct?(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :direct?, 1)

  @doc """
  Lets a watch that the owner made follow all direct messages of source `id`, also one of a linked
  machine. Off, a read that runs saves nothing more, what waits for such watches is dropped, and
  they stay and start silent when it is on again.
  """
  @spec include_direct(String.t(), boolean()) :: :ok
  def include_direct(id, include?) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)
        source = Repo.get!(Source, id)
        turn(id, include_direct: include?)
        if not include?, do: exclude_direct(source)
        if wanted?(id), do: EventPoll.now(id)
        changed(id)
      end)

    :ok
  end

  defp exclude_direct(%{id: id} = source) do
    {all, others} = id |> heard() |> Repo.all() |> Enum.split_with(&Filter.all_direct?(&1.filter))
    ids = Enum.map(all, & &1.id)
    Deliveries.drop(ids, "direct messages are off")

    Repo.update_all(from(s in Subscription, where: s.id in ^ids),
      set: [status: :starting, updated_at: DateTime.utc_now()]
    )

    Linked.forget(id, &Map.fetch!(providers(), source.provider).direct?(&1))

    # Without another listener the next read starts anew and not from today. With one, the adapter
    # forgets the direct messages alone, so that being on again at once starts silent too.
    if others == [] and not Linked.wanted?(id),
      do: turn(id, cursor: %{}, error: nil),
      else: turn(id, cursor: forget_direct(source))
  end

  defp forget_direct(%{provider: name, cursor: cursor}) do
    provider = Map.fetch!(providers(), name)

    if function_exported?(provider, :forget_direct, 1),
      do: provider.forget_direct(cursor),
      else: cursor
  end

  @doc "Whether `source` may tell what `filter` asks for: all direct messages only while they are on."
  @spec included?(Source.t(), Filter.t()) :: boolean()
  def included?(source, filter),
    do: source.machine != "" or source.include_direct or not Filter.all_direct?(filter)

  # copy: agent
  defp direct_off(name),
    do:
      "Include DMs is off for #{String.capitalize(name)}. #{Identity.display_name()} can turn it on in Settings, under Services."

  @doc "Whether subscription `id` gets the text of authors from outside."
  @spec outside_text?(String.t()) :: boolean()
  def outside_text?(id) do
    Repo.exists?(
      from s in Subscription,
        join: source in assoc(s, :source),
        where: s.id == ^id and source.outside_text
    )
  end

  ## Subscribe

  @doc "Subscribes `session`'s own chat, thread or worker (`subscribe/3`)."
  @spec subscribe(Session.t(), map()) :: {:ok, Subscription.t()} | {:error, String.t()}
  def subscribe(%Session{} = session, args) do
    case Watches.target(session) do
      {:ok, target} ->
        subscribe(target, session.id, args)

      {:error, _a_task} ->
        {:error,
         "Events wake a chat, a thread or a worker. This session runs inside another task, so it cannot subscribe."}
    end
  end

  @doc """
  Subscribes `target` to a connected login, for the session `by` or for the owner. `args` holds
  provider, workspace, login and filter, with string keys, and `machine` for a login of a
  linked one (`Ontic.Events.Linked`). The same wish again answers the
  subscription there is, a paused one too. Nothing that happened before counts.

  With `crossing` true the owner, who was warned, points a work login at a personal place
  (ontic.events.crossing). The other way round there is no such wish.
  """
  @spec subscribe(Watches.target(), String.t() | :owner, map()) ::
          {:ok, Subscription.t()} | {:error, String.t()}
  def subscribe(target, by, %{"machine" => "" <> _ = machine} = args) do
    if machine in ["", Ontic.Instances.name()],
      do: subscribe(target, by, Map.delete(args, "machine")),
      else: subscribe_there(target, by, machine, args)
  end

  def subscribe(target, by, args) do
    with :ok <- reachable(target),
         {:ok, domain} <- heard_domain(target, by, args, ""),
         {:ok, name, provider} <- provider(args["provider"]),
         {:ok, account} <- account(name, provider, domain, args) do
      case account do
        # The login is here, and another machine keeps it.
        %{home: home, there: login} ->
          subscribe_there(target, by, home, Map.put(args, "login", login))

        _here ->
          subscribe_here(target, by, args, {name, provider, domain, account})
      end
    end
  end

  defp subscribe_here(target, by, args, {name, provider, domain, account}) do
    with {:ok, filter} <- Filter.new(args["filter"] || %{}, provider.fields()),
         key = [machine: "", connected: true] ++ key(name, account, domain),
         true <- Repo.exists?(from Source, where: ^key) || {:error, not_connected(name)},
         {:ok, filter} <- check(provider, account, filter, by) do
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)

        source = Repo.get_by(Source, key) || Repo.rollback(not_connected(name))
        if not included?(source, filter), do: Repo.rollback(direct_off(name))

        same(source, target, filter) ||
          start!(source, target, filter, by, args["crossing"] == true)
      end)
    end
  end

  # Whose logins `target` may hear: those of its own domain, or work for a personal place when the
  # owner said so.
  # copy: agent
  defp heard_domain(target, by, %{"crossing" => true} = args, machine) do
    cond do
      by != :owner ->
        {:error,
         "An agent cannot point a work login at a personal place. #{Identity.display_name()} can do it on the Watches page."}

      domain(target) != :personal ->
        {:error, "This place is not personal, so nothing crosses."}

      not crossable?(login_at(machine, args)) ->
        {:error, why(:crossing_closed)}

      true ->
        {:ok, :work}
    end
  end

  defp heard_domain(target, _by, _args, _machine), do: {:ok, domain(target)}

  defp login_at(machine, args),
    do: %{machine: machine, provider: args["provider"], workspace: args["workspace"]}

  @doc """
  Whether work events of the login of `source` may reach a personal place here: only while this
  machine serves both domains, and so does the link to the login's machine. A login that is here
  and only kept by the other machine needs no such link, since nothing of the place goes there.
  """
  @spec crossable?(map()) :: boolean()
  def crossable?(%{machine: machine} = source) do
    [:work, :personal] -- Ontic.Instances.local_domains() == [] and
      (machine == "" or Linked.serves_both?(machine) or Home.given_here?(source))
  end

  # The login is of another machine, which says what it has and takes the wish.
  defp subscribe_there(target, by, machine, args) do
    with :ok <- reachable(target),
         {:ok, domain} <- heard_domain(target, by, args, machine),
         {:ok, logins} <- Linked.logins(machine, domain),
         {:ok, login} <- one_of(logins, machine, args),
         true <-
           (args["crossing"] != true or crossable?(login)) || {:error, why(:crossing_closed)},
         {:ok, filter} <- Filter.new(args["filter"] || %{}, login.filters),
         {:ok, filter} <- tidy(login.provider, filter),
         {:ok, filter} <- Linked.check(login, domain, filter, by) do
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)
        source = source_there!(login.provider, login, machine, domain)

        same(source, target, filter) ||
          start!(source, target, filter, by, args["crossing"] == true)
      end)
    end
  end

  @doc "The source here for `login` of the linked `machine`, made if it is new. It needs a transaction."
  @spec source_there!(String.t(), map(), String.t(), :work | :personal) :: Source.t()
  def source_there!(name, login, machine, domain) do
    # Under a login's name of its own, since the same login can be here too.
    kept = %{login | login: Linked.kept_login(login.login, machine)}
    key = [{:machine, machine} | key(name, kept, domain)]
    source = Repo.get_by(Source, key) || struct!(Source, key)
    source = Repo.insert_or_update!(Ecto.Changeset.change(source, connected: true))
    Repo.after_commit(&used!/0)
    source
  end

  @doc """
  The source of `login` of this machine. One that is new here is off, and one that was given to
  another machine is heard there.
  """
  @spec source_here!(String.t(), map(), :work | :personal) :: Source.t()
  def source_here!(name, login, domain) do
    key = [{:machine, ""} | key(name, login, domain)]

    case Repo.get_by(Source, key) do
      nil -> Repo.insert!(struct!(Source, key))
      %{given: true} = given -> Home.there(given) || given
      here -> here
    end
  end

  @doc "Whether this Ontic knows the service `name`."
  @spec service?(term()) :: boolean()
  def service?(name), do: is_map_key(providers(), name)

  defp one_of(logins, machine, args) do
    named = Map.take(args, ~w(provider workspace login))
    fits = for l <- logins, Enum.all?(named, fn {k, v} -> v in [nil, field(l, k)] end), do: l

    case {fits, logins} do
      {[login], _all} -> {:ok, login}
      {_none, []} -> {:error, "#{machine} has no login connected that can wake this place."}
      {_none_or_many, all} -> {:error, "Name one login of #{machine}: #{known(all)}."}
    end
  end

  defp field(login, "provider"), do: login.provider
  defp field(login, "workspace"), do: login.workspace
  defp field(login, "login"), do: login.login

  defp known(logins),
    do: Enum.map_join(logins, ", ", &"#{&1.provider} / #{&1.workspace} / #{&1.login}")

  # What stays with the place is written as the service writes it, without asking the service.
  defp tidy(name, filter) do
    with %{^name => module} <- providers(),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :tidy, 1),
         do: module.tidy(filter),
         else: (_none -> {:ok, filter})
  end

  @doc """
  The place of a watch as the service of `login` names it, for the owner of the number
  `home_gen`. `login` holds machine ("" for this one), provider, workspace and login. For a login
  of this machine the answer says also whose it is (`principal`).
  """
  @spec check_watch(map(), Filter.t(), pos_integer()) ::
          {:ok, %{filter: Filter.t(), principal: String.t() | nil}} | {:error, String.t()}
  def check_watch(%{machine: ""} = login, filter, home_gen) do
    asker = %{machine: Ontic.Instances.name(), owner?: true, home_gen: home_gen}

    with {:ok, source} <- here(login),
         {:ok, filter, _facts} <- check_wish(source, filter, fields(source), asker),
         {:ok, principal} <- bound(source),
         do: {:ok, %{filter: filter, principal: principal}}
  end

  def check_watch(login, filter, home_gen) do
    with {:ok, filter} <- Linked.check_watch(login, filter, home_gen),
         do: {:ok, %{filter: filter, principal: nil}}
  end

  @doc """
  Subscribes `target`, a watch with its `numbers`, to what `check_watch/3` answered. It runs in
  the transaction that saves the watch, under `lock!/0`, and rolls it back with words when the
  place was taken meanwhile. `save` gets the source and saves the watch.
  """
  @spec watch!(map(), map(), map(), (Source.t() -> Watches.target())) :: Subscription.t()
  def watch!(%{machine: ""} = login, checked, numbers, save) do
    source =
      case here(login) do
        {:ok, source} -> source
        {:error, why} -> Repo.rollback(why)
      end

    with {:error, why} <- Linked.hold_here!(source, checked.filter, numbers, checked.principal),
         do: Repo.rollback(why)

    start!(source, save.(source), checked.filter, :owner, false)
  end

  def watch!(login, checked, _numbers, save) do
    source = source_there!(login.provider, login, login.machine, :work)
    start!(source, save.(source), checked.filter, :owner, false)
  end

  # A machine that keeps a login reads it from its own cursor, so a watch begins there.
  defp here(login) do
    case Repo.get_by(
           Source,
           [connected: true, machine: ""] ++ key(login.provider, login, :work)
         ) do
      nil -> {:error, not_connected(login.provider)}
      %{home: ""} = source -> {:ok, source}
      %{home: home} -> {:error, "#{home} keeps this login now, so a watch of it starts there."}
    end
  end

  defp bound(%{principal_id: "" <> _ = id}), do: {:ok, id}
  defp bound(source), do: principal(source)

  @doc "The filter fields that the service of `source` can answer."
  @spec fields(Source.t()) :: [String.t()]
  def fields(source), do: Map.fetch!(providers(), source.provider).fields()

  @doc """
  The filter a linked machine wishes for, of the fields `spoken`, as the service takes it. Direct
  messages go over a link only for the owner (`owner?`), and while the login includes them.
  States go only to a watch, which names its `home_gen`, and only to the `machine` that holds
  their place (`Linked.held/4`). The facts are what the service says of the filter.
  """
  @spec check_wish(Source.t(), term(), [String.t()], Linked.asker()) ::
          {:ok, Filter.t(), map()} | {:error, String.t()}
  def check_wish(source, given, spoken, %{owner?: owner?} = asker) do
    provider = Map.fetch!(providers(), source.provider)
    fields = for field <- provider.fields(), field in spoken, do: field

    by = if owner?, do: :owner, else: "linked"

    with {:ok, filter} <- Filter.new(given, fields),
         states? = states?(provider, filter),
         :ok <- a_watch(provider, filter, states?, asker),
         {:ok, filter, facts} <-
           ask_check(provider, account_of(source, states?), filter, by, asker.home_gen),
         :ok <- if(states?, do: Linked.held(source.places, filter, asker), else: :ok) do
      if over_a_link?(source, filter, owner?),
        do: {:ok, filter, facts},
        else: {:error, not_over_a_link(source, owner?)}
    end
  end

  @doc "Whether `source` may tell a linked machine what `filter` asks for, for its owner or not."
  @spec over_a_link?(Source.t(), Filter.t(), boolean()) :: boolean()
  def over_a_link?(source, filter, owner?) do
    provider = Map.fetch!(providers(), source.provider)

    (owner? and source.include_direct) or not has_direct?(provider) or
      not provider.direct?(filter)
  end

  # A watch wants states of one place and nothing else.
  defp a_watch(_provider, _filter, false, %{home_gen: nil}), do: :ok

  defp a_watch(provider, %{"kinds" => kinds, "resources" => [_one]} = filter, true, %{
         home_gen: gen
       })
       when is_integer(gen) and map_size(filter) == 2 do
    if kinds -- provider.state_kinds() == [], do: :ok, else: {:error, only_a_watch()}
  end

  defp a_watch(_provider, _filter, _states?, _asker), do: {:error, only_a_watch()}

  # copy: agent
  defp only_a_watch,
    do: "These kinds are for the watch of a whole project, not for a subscription."

  defp states?(provider, filter) do
    Code.ensure_loaded?(provider) and function_exported?(provider, :state_kinds, 0) and
      Enum.any?(filter["kinds"] || [], &(&1 in provider.state_kinds()))
  end

  @doc """
  Whose login `source` is now, for the first watch of a project on it and before another machine
  keeps it. One that another machine reads was asked for when it was given away.
  """
  @spec principal(Source.t()) :: {:ok, String.t()} | {:error, String.t()}
  def principal(%Source{reader: "" <> _ = reader, principal_id: id}) when reader != "",
    do: {:ok, id}

  def principal(source) do
    provider = Map.fetch!(providers(), source.provider)

    if exports?(provider, :principal, 1),
      do: provider.principal(account_of(source, false)),
      else: {:error, "#{String.capitalize(source.provider)} does not say who is signed in."}
  end

  defp exports?(module, name, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, name, arity)

  # The login is on another machine, which checks whose it is with each read.
  defp account_of(%{reader: "" <> _ = reader} = source, _states?) when reader != "",
    do: %{far: source}

  # Whose login it is counts only where a watch reads, so other subscriptions stay as they are.
  defp account_of(%{principal_id: id} = source, true) when is_binary(id),
    do: source |> account_of(false) |> Map.put(:principal, id)

  defp account_of(source, _states?), do: Map.take(source, [:workspace, :login])

  # copy: agent
  defp not_over_a_link(_source, false),
    do:
      "An agent cannot subscribe to direct messages. #{Identity.display_name()} can do it for you."

  defp not_over_a_link(source, true),
    do: direct_off(source.provider) <> " That is on #{Ontic.Instances.name()}."

  # An adapter may ask its service, so this comes before the transaction.
  defp check(provider, account, filter, by) do
    if states?(provider, filter) do
      {:error, only_a_watch()}
    else
      with {:ok, filter, _facts} <- ask_check(provider, account, filter, by), do: {:ok, filter}
    end
  end

  defp ask_check(provider, account, filter, by, home_gen \\ nil)

  defp ask_check(_provider, %{far: source}, filter, by, home_gen) do
    with {:ok, filter} <- tidy(source.provider, filter),
         do: Linked.ask_check(Home.login(source), source.domain, filter, by, home_gen)
  end

  defp ask_check(provider, account, filter, by, _home_gen) do
    if function_exported?(provider, :check, 3) do
      case provider.check(account, filter, by) do
        {:ok, filter} -> fields_of(provider, filter, %{})
        {:ok, filter, facts} -> fields_of(provider, filter, facts)
        {:error, _why} = error -> error
      end
    else
      {:ok, filter, %{}}
    end
  end

  defp fields_of(provider, filter, facts),
    do: with({:ok, filter} <- Filter.new(filter, provider.fields()), do: {:ok, filter, facts})

  defp reachable(target) do
    if reason = gone(target),
      do: {:error, "No event can get there: #{why(reason)}."},
      else: :ok
  end

  @doc """
  Whether there is a service to subscribe to, signed in or not, here or on a linked machine. It
  answers at once.
  """
  @spec offered?() :: boolean()
  def offered?, do: providers() != %{} and (offered_here?() or Linked.offered?())

  @doc """
  Whether an agent gets the tools for events. A session reads its tools once, at its start, so a
  linked machine is enough: whether it has a login is known only later, and the tools say it.
  """
  @spec tools?() :: boolean()
  def tools?, do: offered?() or (providers() != %{} and Linked.linked?())

  @doc "Whether this machine itself has a service to connect."
  @spec offered_here?() :: boolean()
  def offered_here?, do: Enum.any?(providers(), fn {_name, module} -> here?(module) end)

  defp here?(module) do
    Code.ensure_loaded?(module) and
      (not function_exported?(module, :here?, 0) or module.here?())
  end

  @doc """
  The logins `target` may subscribe to, each with the filters its service knows. One that cannot
  be read now has an `error`.
  """
  @spec available(Watches.target()) :: [map()]
  def available(target) do
    domain = domain(target)

    for {name, provider} <- providers(), account <- accounts(name, provider, domain) do
      account
      |> Map.take([:workspace, :login, :error])
      |> Map.merge(%{provider: name, filters: provider.fields()})
    end
  end

  @doc "The same for the logins of linked machines, each with its `machine`. It asks them."
  @spec available_there(Watches.target()) :: [map()]
  def available_there(target), do: target |> domain() |> Linked.available()

  @doc "The subscriptions of `target`, newest first, with those that ended in the last week."
  @spec of(Watches.target()) :: [Subscription.t()]
  def of({type, id}) do
    week = DateTime.add(DateTime.utc_now(), -@keep_days, :day)

    from(s in Subscription,
      where: s.target_type == ^type and s.target_id == ^id,
      where: s.status in ^@open or s.ended_at > ^week,
      order_by: [desc: s.inserted_at]
    )
    |> Repo.all()
    |> with_source()
  end

  @doc "`subscriptions` with their source."
  @spec with_source([Subscription.t()]) :: [Subscription.t()]
  def with_source(subscriptions), do: Repo.preload(subscriptions, :source)

  defp provider(name) do
    case providers() do
      %{^name => module} ->
        {:ok, name, module}

      none when none == %{} ->
        {:error, "This Ontic has no source of events yet."}

      known ->
        {:error, "There is no source #{inspect(name)}. There is #{names(Map.keys(known))}."}
    end
  end

  defp providers, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :providers, %{})

  # The logins on this machine and those that are kept here for another one.
  defp accounts(name, provider, domain) do
    moved =
      for source <- Repo.all(from s in Source, where: s.connected and s.machine == ""),
          source.provider == name and source.domain == domain,
          source.given or source.reader != "",
          into: %{},
          do: {{source.workspace, source.login}, moved(source)}

    own = for a <- provider.accounts(domain), do: Map.get(moved, {a.workspace, a.login}, a)
    own ++ (Map.values(moved) -- own)
  end

  defp moved(%Source{given: true} = source),
    do: %{
      workspace: source.workspace,
      login: source.login,
      home: source.home,
      there: Home.login_there(source)
    }

  defp moved(source), do: %{workspace: source.workspace, login: source.login, far: source}

  # With one login the caller need not name it.
  defp account(name, provider, domain, args) do
    accounts = accounts(name, provider, domain)

    fits =
      for account <- accounts,
          args["workspace"] in [nil, account.workspace] or account.workspace == nil,
          args["login"] in [nil, account.login],
          do: account

    case fits do
      [%{error: words}] -> {:error, words}
      [account] -> {:ok, account}
      _none_or_many when accounts == [] -> {:error, "This source has no #{domain} login here."}
      _none_or_many -> {:error, "Name one workspace and login: #{names(accounts)}."}
    end
  end

  defp names(list) do
    Enum.map_join(list, ", ", fn
      %{workspace: nil, login: login} -> login
      %{workspace: workspace, login: login} -> "#{workspace} / #{login}"
      name -> name
    end)
  end

  defp key(name, account, domain),
    do: [provider: name, workspace: account.workspace, login: account.login, domain: domain]

  # copy: agent
  defp not_connected(name),
    do:
      "#{String.capitalize(name)} is not connected to Ontic. #{Identity.display_name()} can connect it in Settings, under Services."

  defp same(source, {type, id}, filter) do
    from(s in Subscription,
      where:
        s.source_id == ^source.id and s.status in ^@open and s.target_type == ^type and
          s.target_id == ^id
    )
    |> Repo.all()
    |> Enum.find(&(&1.filter == filter))
  end

  defp start!(source, {type, id}, filter, by, crossing?) do
    subscription =
      Repo.insert!(%Subscription{
        source_id: source.id,
        target_type: type,
        target_id: id,
        created_by_session_id: if(by != :owner, do: by),
        wish_id: Ecto.UUID.generate(),
        crossing: crossing?,
        filter: filter
      })

    :ok = EventPoll.now(source.id)
    :ok = changed(source.id)
    subscription
  end

  ## Change

  @doc """
  Changes the open subscription `id` of `target`, which keeps its id and what it heard. `changes`
  holds what is to change:

    * `filter`, a map of field to its new values. A field with none goes, and one that is not
      named stays. With another filter it starts silent, as a new one does, and what waited
      under the old one is dropped. A paused one stays paused.
    * `muted_until`, a time until which it tells nothing, or nil. What waited is dropped.
    * `expires_at`, a time at which it ends, or nil.
  """
  @spec update(Watches.target(), String.t() | :owner, String.t(), map()) ::
          {:ok, Subscription.t()} | {:error, String.t()}
  def update(target, by, id, changes) do
    with {:ok, subscription} <- own(target, id),
         true <- subscription.status != :ended || {:error, "This subscription has ended."},
         source = Repo.get!(Source, subscription.source_id),
         true <-
           !misfit(subscription, source) || {:error, "Its place cannot hear this service now."},
         true <-
           (not subscription.crossing or by == :owner or (changes[:filter] || %{}) == %{}) ||
             {:error,
              "It brings work to a personal place, so only #{Identity.display_name()} can change what it hears."},
         {:ok, filter} <- changed_filter(subscription, source, changes[:filter] || %{}, by) do
      times = Map.take(changes, [:muted_until, :expires_at])

      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)
        now = Repo.reload!(subscription)
        if now.status == :ended, do: Repo.rollback("This subscription has ended.")
        other = same(source, target, filter)

        if other && other.id != now.id,
          do: Repo.rollback("Your subscription #{other.id} has this filter already.")

        set = if filter == now.filter, do: times, else: Map.merge(times, anew(now, filter))
        saved = now |> Ecto.Changeset.change(set) |> Repo.update!()
        if filter != now.filter, do: Deliveries.drop([now.id], "its filter was changed")
        if muted?(saved), do: Deliveries.drop([now.id], "muted")
        if saved.status == :starting, do: EventPoll.now(source.id)
        changed(source.id)
        saved
      end)
    end
  end

  defp anew(subscription, filter) do
    status = if subscription.status == :paused, do: :paused, else: :starting
    %{filter: filter, status: status, wish_id: Ecto.UUID.generate(), echoes: 0}
  end

  defp changed_filter(%{filter: filter}, _source, changes, _by) when changes == %{},
    do: {:ok, filter}

  defp changed_filter(%{filter: filter}, source, changes, by) do
    {gone, set} = Map.split_with(changes, fn {_field, values} -> values in [[], [""]] end)
    wanted = filter |> Map.merge(set) |> Map.drop(Map.keys(gone))
    provider = Map.fetch!(providers(), source.provider)

    cond do
      wanted == filter ->
        {:ok, filter}

      source.machine == "" ->
        with {:ok, wanted} <- Filter.new(wanted, provider.fields()),
             {:ok, wanted} <- check(provider, account_of(source, false), wanted, by),
             do:
               if(included?(source, wanted),
                 do: {:ok, wanted},
                 else: {:error, direct_off(source.provider)}
               )

      true ->
        with {:ok, wanted} <- Filter.new(wanted, provider.fields()),
             {:ok, wanted} <- tidy(source.provider, wanted),
             do: Linked.check(source, source.domain, wanted, by)
    end
  end

  @doc "Whether `subscription` tells nothing now although it is not paused."
  @spec muted?(Subscription.t()) :: boolean()
  def muted?(%Subscription{muted_until: nil}), do: false
  def muted?(%Subscription{muted_until: at}), do: DateTime.after?(at, DateTime.utc_now())

  @doc "Whether the end that `subscription` was given is over."
  @spec expired?(Subscription.t()) :: boolean()
  def expired?(%Subscription{expires_at: nil}), do: false
  def expired?(%Subscription{expires_at: at}), do: not DateTime.after?(at, DateTime.utc_now())

  @doc "The newest `limit` events that subscription `id` of `target` matched, as `matches/1`."
  @spec recent(Watches.target(), String.t(), pos_integer()) ::
          {:ok, [map()]} | {:error, String.t()}
  def recent(target, id, limit) do
    with {:ok, subscription} <- own(target, id),
         do: {:ok, subscription.id |> matches() |> Enum.take(limit)}
  end

  ## Pause

  @doc "Stops subscription `id` of `target` until `resume/2`. One that has ended is refused."
  @spec pause(Watches.target(), String.t()) :: {:ok, Subscription.t()} | {:error, String.t()}
  def pause(target, id) do
    change(target, id, @heard, :paused, fn subscription ->
      Deliveries.drop([subscription.id], "paused")

      if wanted?(subscription.source_id),
        do: turn(subscription.source_id),
        else: forget(subscription.source_id)
    end)
  end

  @doc "Goes on with a paused subscription, silently: nothing from before now counts."
  @spec resume(Watches.target(), String.t()) :: {:ok, Subscription.t()} | {:error, String.t()}
  def resume(target, id) do
    with {:ok, subscription} <- own(target, id),
         source = Repo.get!(Source, subscription.source_id),
         reason when is_nil(reason) <- misfit(subscription, source) do
      change(target, id, [:paused], :starting, &EventPoll.now(&1.source_id))
    else
      {:error, _none} = error ->
        error

      :domain_changed ->
        {:error, "It stays paused: #{why(:domain_changed)}, which this login does not serve."}

      reason ->
        {:ok, subscription} = own(target, id)
        finish([subscription], reason)
        {:error, "This subscription ended: #{why(reason)}."}
    end
  end

  # From one of `from` to `status`. One that is there already stays as it is.
  defp change(target, id, from, status, then) do
    with {:ok, %{id: id} = subscription} <- own(target, id) do
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)
        now = DateTime.utc_now()
        wish = Ecto.UUID.generate()
        set = [status: status, end_reason: nil, wish_id: wish, echoes: 0, updated_at: now]
        change = from s in Subscription, where: s.id == ^id and s.status in ^from

        if Repo.update_all(change, set: set) == {1, nil} do
          then.(subscription)
          changed(subscription.source_id)
        end

        now = Repo.reload!(subscription)
        if now.status == :ended, do: Repo.rollback("This subscription has ended."), else: now
      end)
    end
  end

  defp own({type, target_id}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Subscription{} = subscription <-
           Repo.get_by(Subscription, id: id, target_type: type, target_id: target_id) do
      {:ok, subscription}
    else
      _none -> {:error, "You have no such subscription."}
    end
  end

  ## End

  @doc "Ends subscription `id` of `target`. One that has ended keeps its reason."
  @spec unsubscribe(Watches.target(), String.t()) ::
          {:ok, Subscription.t()} | {:error, String.t()}
  def unsubscribe(target, id) do
    with {:ok, subscription} <- own(target, id) do
      finish([subscription], :unsubscribed)
      {:ok, Repo.reload!(subscription)}
    end
  end

  @doc "Ends every subscription of `target` with `reason`."
  @spec end_for_target(Watches.target(), atom() | String.t()) :: :ok
  def end_for_target({type, id}, reason) do
    from(s in Subscription,
      where: s.status in ^@open and s.target_type == ^type and s.target_id == ^id
    )
    |> Repo.all()
    |> finish(reason)
  end

  defp finish([], _reason), do: :ok

  defp finish(subscriptions, reason) do
    ids = Enum.map(subscriptions, & &1.id)
    now = DateTime.utc_now()

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)

        Repo.update_all(from(s in Subscription, where: s.id in ^ids and s.status in ^@open),
          set: [status: :ended, end_reason: to_string(reason), ended_at: now, updated_at: now]
        )

        # What it heard goes on to where its thread is now.
        if reason != :moved_away, do: Deliveries.drop(ids, to_string(reason))

        for id <- subscriptions |> Enum.map(& &1.source_id) |> Enum.uniq() do
          if not wanted?(id), do: forget(id, reason)
          changed(id)
        end

        :ok
      end)

    :ok
  end

  @doc "Forgets source `id` once nobody wants anything of it, also no linked machine."
  @spec unwanted(String.t()) :: :ok
  def unwanted(id) do
    # Of one that was given away it still holds what linked machines have not fetched.
    if not wanted?(id) and not Repo.exists?(from s in Source, where: s.id == ^id and s.given),
      do: forget(id)

    :ok
  end

  @doc """
  The end of the reads of a source that nobody wants. The linked machine that reads it hears
  that it can stop. One read here is forgotten, as when a linked machine did not ask for weeks.
  """
  @spec leave(String.t()) :: :ok | {:error, String.t()}
  def leave(id) do
    case Repo.get(Source, id) do
      nil -> :ok
      %Source{machine: ""} -> unwanted(id)
      source -> Linked.leave(source)
    end
  end

  # Nobody hears source `id` any more, so nothing of it stays. Another machine that reads it is
  # told by the job that runs once more. For a thread that moved away that is the next one in line,
  # so the new subscription has a minute to go on from the old one's wish there.
  defp forget(id, reason \\ nil) do
    there? = Repo.exists?(from s in Source, where: s.id == ^id and s.machine != "")

    cond do
      not there? -> EventPoll.stop(id)
      reason != :moved_away -> EventPoll.now(id)
      true -> :ok
    end

    Linked.forget(id)
    turn(id, cursor: %{}, error: nil)
    untold = Deliveries.untold()
    Repo.delete_all(from r in Record, where: r.source_id == ^id and r.id not in subquery(untold))
  end

  # A read that still runs from the version before saves nothing more.
  defp turn(id, set \\ []) do
    set = [{:updated_at, DateTime.utc_now()} | set]
    Repo.update_all(from(s in Source, where: s.id == ^id), set: set, inc: [version: 1])
  end

  ## Read

  @doc """
  Whether source `id` is connected and somebody listens to it now, here or on a linked machine.
  A paused one does not.
  """
  @spec wanted?(String.t()) :: boolean()
  def wanted?(id) do
    Repo.exists?(from s in Source, where: s.id == ^id and not s.given) and
      (Repo.exists?(heard(id)) or Linked.wanted?(id) or offered_away?(id))
  end

  # The job that reads it also offers it again.
  defp offered_away?(id),
    do: Repo.exists?(from s in Source, where: s.id == ^id and s.connected and s.home != "")

  @doc """
  Reads source `id` to its end and keeps what is new. `:busy` says that another read of it
  runs or moved the cursor, and nothing of this page was kept. The lock belongs to the process,
  so one that dies leaves none behind, and the next read goes on from the last page that was
  saved. A service that asked for time is left alone until then.
  """
  @spec read(String.t()) :: :ok | :busy | {:error, String.t()}
  def read(id) do
    lock = {{__MODULE__, id}, self()}

    case :global.trans(lock, fn -> read_locked(Repo.get(Source, id)) end, [node()], 0) do
      :aborted -> :busy
      answer -> answer
    end
  end

  defp read_locked(nil), do: :ok

  # Those that start now have heard nothing until the last page of this read is saved.
  defp read_locked(source) do
    # Before the new events, so that none of them joins a message that nobody sends.
    :ok = Deliveries.give_up_lost()
    # A watch starts with its first state (`Linked.put_states!/3`).
    subscriptions =
      for s <- fit(source), s.status == :starting, s.target_type != :sentry_link, do: s.id

    wishes = for w <- Linked.wished(source.id), w.status == :starting, !w.wish_gen, do: w.id
    starting = %{subscriptions: subscriptions, wishes: wishes}
    answer = if waits?(source), do: :ok, else: pages(source, starting)
    prune()
    answer
  end

  defp waits?(%Source{wait_until: nil}), do: false
  defp waits?(source), do: DateTime.after?(source.wait_until, DateTime.utc_now())

  defp prune do
    old = DateTime.add(DateTime.utc_now(), -@keep_days, :day)
    untold = Deliveries.untold()

    Repo.delete_all(
      from r in Record, where: r.inserted_at < ^old and r.id not in subquery(untold)
    )

    Linked.prune()
    Deliveries.prune(old)
  end

  @nobody %{subscriptions: [], wishes: []}

  # Another machine reads this one. It says who is past the silent start.
  defp pages(%Source{machine: machine} = source, starting) when machine != "" do
    with [_ | _] = subscriptions <- fit(source),
         left = Enum.filter(subscriptions, &(gone({&1.target_type, &1.target_id}) == :moved_away)),
         {:ok, page} <- Linked.page(source, subscriptions),
         {ready, not_ready} = Enum.split_with(subscriptions, &(&1.wish_id in page.ready)),
         started = for(s <- ready, s.status == :starting, do: s.id),
         lapsed = for(s <- not_ready, s.status == :active, do: s.wish_id),
         {:ok, source} <- save(source, page, %{@nobody | subscriptions: started}, lapsed) do
      if page.more?, do: pages(source, starting), else: finish(left, :moved_away)
    else
      [] -> :ok
      {:kept, there, login} -> Home.follow(source, there, login)
      {:error, :moved} -> :busy
      {:error, reason} -> failed(source, reason, nil)
    end
  end

  defp pages(source, starting) do
    subscriptions = fit(source)
    own = watches_here(source, subscriptions)
    wishes = Linked.wished(source.id) ++ own
    others = for s <- subscriptions, s.target_type != :sentry_link, do: s

    with [_ | _] = wishing <- others ++ wishes,
         {:ok, _name, provider} <- provider(source.provider),
         {:ok, source} <- bind(source, own),
         wanted = wishing |> Enum.map(&wanted/1) |> Enum.uniq(),
         named? = Enum.any?(wishes, & &1.wish_gen) or Lead.shared?(source.id),
         account = account_of(source, named?),
         {:ok, page} <- one_page(provider, account, wanted, source, wishing),
         whole? = not page.more? and page[:stop] == nil,
         {:ok, source} <- save(source, page, if(whole?, do: starting, else: @nobody)),
         nil <- page[:stop] do
      if page.more?, do: pages(source, starting), else: :ok
    else
      [] -> :ok
      {:error, :moved} -> :busy
      {:error, reason} -> failed(source, reason, nil)
      {:wait, seconds, reason} -> failed(source, reason, seconds)
      {:sign_in, reason} -> signed_out(source, reason)
    end
  end

  # Another machine that has the login goes on, if there is one.
  defp signed_out(source, reason) do
    case Lead.shared?(source.id) && Lead.signed_out(source) do
      :moved -> :ok
      {:nobody, [_, _ | _] = machines} -> failed(source, nobody(source, machines), nil)
      _alone -> failed(source, reason, nil)
    end
  end

  defp nobody(source, machines) do
    names = for name <- machines, do: if(name == "", do: Ontic.Instances.name(), else: name)
    "#{String.capitalize(source.provider)} needs a sign-in on #{Enum.join(names, " and ")}."
  end

  @doc "What the places want to hear of `source`, as the machine with its login may know it."
  @spec wanted_filters(Source.t()) :: [Filter.t()]
  def wanted_filters(source) do
    for %{filter: filter} <- fit(source) ++ Linked.wished(source.id),
        uniq: true,
        do: Map.take(filter, ~w(kinds resources))
  end

  @doc "Whether the service shows the places of `wanted` to the login of `source` on this machine."
  @spec shows(Source.t(), String.t(), [Filter.t()]) :: :ok | {:error, String.t()}
  def shows(source, principal, wanted) do
    provider = Map.fetch!(providers(), source.provider)
    account = %{workspace: source.workspace, login: source.login, principal: principal}
    places = wanted |> Enum.flat_map(&(&1["resources"] || [])) |> Enum.uniq()

    case places -- [Filter.direct()] do
      [] ->
        :ok

      places ->
        with {:ok, _filter, _facts} <-
               ask_check(provider, account, %{"resources" => places}, :owner),
             do: :ok
    end
  end

  defp one_page(_provider, %{far: source}, wanted, _source, wishing) do
    looks? = &(Map.get(&1, :text) == true or Map.has_key?(&1.filter, "text_any"))
    Home.read(source, wanted, source.outside_text or Enum.any?(wishing, looks?))
  end

  defp one_page(provider, account, wanted, source, _wishing),
    do: counted(source, account, &provider.read(&1, wanted, source.cursor))

  # How often Sentry was asked decides what a watch may cost (ontic.sentry.days).
  defp counted(%{provider: "sentry"} = source, account, fun) do
    {answer, {requests, pauses}} = Ontic.Events.Mcpd.counted(account, fun)

    if requests > 0 do
      same = from s in Source, where: s.id == ^source.id
      days = Repo.one(from s in same, select: s.days) || %{}
      counts = %{"requests" => requests, "pauses" => pauses}
      Repo.update_all(same, set: [days: Sentry.Days.add(days, DateTime.utc_now(), counts)])
    end

    answer
  end

  defp counted(_source, account, fun), do: fun.(account)

  @doc "A page of the login of `source` here, for the machine that keeps it (`Ontic.Events.Home`)."
  @spec ask_page(Source.t(), Ontic.Events.Provider.account(), [Filter.t()], map()) ::
          {:ok, Ontic.Events.Provider.page()}
          | {:error | :sign_in, String.t()}
          | {:wait, pos_integer(), String.t()}
  def ask_page(source, account, wanted, cursor) do
    provider = Map.fetch!(providers(), source.provider)
    counted(source, account, &provider.read(&1, wanted, cursor))
  end

  @doc "`cursor` without what only the login that got it can go on from."
  @spec restart(Source.t(), map()) :: map()
  def restart(source, cursor) do
    provider = Map.fetch!(providers(), source.provider)
    if exports?(provider, :restart, 1), do: provider.restart(cursor), else: cursor
  end

  @doc "Whether the login of `source` lets another machine ask for what `wanted` names."
  @spec directs_allowed(Source.t(), [Filter.t()]) :: :ok | {:error, String.t()}
  def directs_allowed(source, wanted) do
    if Enum.all?(wanted, &over_a_link?(source, &1, true)),
      do: :ok,
      else: {:error, not_over_a_link(source, true)}
  end

  @doc "What `event` says to another machine, with its secrets taken out."
  @spec over_a_link(map()) :: map()
  def over_a_link(event), do: kept(event, @linked_text_bytes)

  @doc "Saves the `rows` that waited at the machine of the linked `source`, before it moves."
  @spec heard_there(Source.t(), [map()]) :: :ok
  def heard_there(source, rows) do
    events = for row <- rows, %{wishes: _} = event <- Linked.event(row), do: event

    if events != [],
      do: save(source, %{events: events, cursor: source.cursor, states: []}, @nobody)

    :ok
  end

  # The watches of this machine that hold their project, in the form of a linked machine's wish.
  defp watches_here(source, subscriptions) do
    watches = Sentry.watches(subscriptions)
    here = Ontic.Instances.name()

    for %{id: id} = s <- subscriptions,
        link = watches[id],
        Linked.held(source.places, s.filter, %{
          machine: here,
          owner?: true,
          home_gen: link.home_gen
        }) ==
          :ok,
        do: %{
          id: s.wish_id,
          wish: s.wish_id,
          machine: here,
          filter: s.filter,
          status: s.status,
          wish_gen: link.wish_gen
        }
  end

  # The owner turned the login off and on, and the watch goes on as who is signed in now.
  defp bind(%{principal_id: nil} = source, [_ | _]) do
    with {:ok, id} <- principal(source) do
      Repo.update_all(from(s in Source, where: s.id == ^source.id and s.connected),
        set: [principal_id: id]
      )

      {:ok, %{source | principal_id: id}}
    end
  end

  defp bind(source, _own), do: {:ok, source}

  # Its row is new each time the watch begins, also when another machine takes over.
  defp wanted(%{wish_gen: gen, id: id, filter: filter}) when is_integer(gen),
    do: Map.put(filter, "readers", [id])

  defp wanted(%{filter: filter}), do: filter

  # The reason can hold what the service answered, so it is screened like an event.
  defp failed(source, reason, seconds) do
    reason = screened(reason, 500) || "The read failed, and its reason could not be screened."
    now = DateTime.utc_now()
    wait_until = seconds && DateTime.add(now, seconds)
    {reads, since} = streak(source, reason, seconds, now)

    Repo.update_all(from(s in Source, where: s.id == ^source.id),
      set: [error: reason, wait_until: wait_until, failed_reads: reads, failing_since: since]
    )

    if reason != source.error, do: changed(source.id)
    if reads == @failing_after and source.failed_reads < reads, do: Attention.broadcast()

    {:error, reason}
  end

  # An error that was taken away ends the row of failures. A pause that the service asked for and a
  # machine that is away say nothing of the login, so they do not count.
  defp streak(source, reason, seconds, now) do
    {reads, since} =
      if source.error, do: {source.failed_reads, source.failing_since}, else: {0, nil}

    machine = if source.machine != "", do: source.machine, else: source.reader

    if seconds != nil or Linked.away?(machine, reason),
      do: {reads, since},
      else: {reads + 1, since || now}
  end

  @doc """
  The logins that somebody listens to and that failed #{@failing_after} reads in a row or more, the
  oldest first (ontic.events.failing_login). Reads come once a minute while the machine is awake.
  """
  @spec failing() :: [Source.t()]
  def failing do
    for source <- Repo.all(from s in failing_query(), order_by: s.failing_since),
        wanted?(source.id),
        do: source
  end

  @doc "The query behind `failing/0`, which also finds logins that nobody listens to any more."
  @spec failing_query() :: Ecto.Query.t()
  def failing_query do
    from s in Source,
      where: s.connected and not s.given and not is_nil(s.error),
      where: s.failed_reads >= @failing_after
  end

  # The subscriptions that still may hear this source. A thread can move to a project of the
  # other domain, which pauses them, and a target can be gone, which ends them. The reason stays.
  # One whose time is over hears nothing more, and ends once nothing of it waits to be told.
  defp fit(source) do
    {over, open} = source.id |> heard() |> Repo.all() |> Enum.split_with(&expired?/1)
    waiting = Deliveries.waiting(Enum.map(over, & &1.id))
    finish(Enum.reject(over, &(&1.id in waiting)), :expired)

    for s <- open,
        included?(source, s.filter),
        reason = unfit(%{s | source: source}) || :fits,
        reason == :fits or (reason == :moved_away and source.machine != ""),
        do: s
  end

  @doc """
  Why the place of `subscription` may not hear its source now, or nil. One in the other domain is
  paused, since a thread can move back. For any other reason the subscription ends. One whose thread
  moved away and that a linked machine reads for ends with the next answer of that machine, since
  something can still wait there for it.
  """
  @spec unfit(Subscription.t()) :: atom() | nil
  def unfit(%Subscription{} = subscription) do
    reason = misfit(subscription, subscription.source)
    there? = subscription.source.machine != ""

    case reason do
      nil -> :ok
      :domain_changed -> stand_still(subscription, reason)
      :moved_away when there? and subscription.status in @heard -> :ok
      _for_good -> finish([subscription], reason)
    end

    reason
  end

  defp stand_still(%{id: id, source_id: source_id}, reason) do
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)
        listens = from s in Subscription, where: s.id == ^id and s.status in ^@heard
        set = [status: :paused, end_reason: to_string(reason), updated_at: DateTime.utc_now()]

        if Repo.update_all(listens, set: set) == {1, nil}, do: stood_still(id, source_id, reason)
      end)

    :ok
  end

  defp stood_still(id, source_id, reason) do
    Deliveries.drop([id], to_string(reason))
    if not wanted?(source_id), do: forget(source_id)
    changed(source_id)
  end

  @doc "Keeps the groups and the state of subscriptions still until the transaction ends."
  @spec lock!() :: term()
  def lock!, do: Repo.advisory_lock!(@lock)

  defp misfit(%{target_type: type, target_id: id, crossing: crossing?}, source) do
    target = {type, id}
    gone = gone(target)

    cond do
      gone -> gone
      domain(target) == source.domain -> nil
      not crossing? or source.domain != :work -> :domain_changed
      crossable?(source) -> nil
      true -> :crossing_closed
    end
  end

  # The screening runs a program, so it comes before the transaction.
  defp save(%{error: error} = source, page, started, lapsed \\ []) do
    subscriptions = fit(source)
    watches = Sentry.watches(subscriptions)

    active =
      for s <- subscriptions,
          s.status == :active or s.id in started.subscriptions,
          not muted?(s),
          do: s

    wishes = Linked.wished(source.id)
    trouble = page[:trouble]
    trouble = if trouble == error, do: error, else: screened(trouble, 500)

    {posts, events} = source |> unseen(page.events) |> Enum.split_with(&(&1[:echo?] == true))

    echoes =
      for s <- active,
          n = Enum.count(posts, &(for_it?(&1, s, started) and Filter.match?(s.filter, &1))),
          n > 0,
          do: {s.id, n}

    found =
      for event <- events do
        readers =
          for s <- active, for_it?(event, s, started), Filter.match?(s.filter, event), do: s.id

        outgoing = Linked.outgoing(wishes, event, &linked(event, &1))
        {record(source, event, readers != []), readers, outgoing}
      end

    Repo.transaction(fn ->
      Repo.advisory_lock!(@lock)
      before = source.read_at
      source = move!(source, page.cursor, trouble)
      # The machine that reads for them forgot them, so they start anew.
      turned? = turn_to!(lapsed, :active, :starting, :wish_id)
      # A linked machine sends what is for them together with the word that they started.
      begun? = turn_to!(started.subscriptions, :starting, :active, :id)
      Linked.start!(started.wishes)
      insert!(found ++ for(post <- posts, do: {record(source, post, false), [], []}))
      Linked.echoed!(wishes, posts)
      count!(echoes, page[:echoes] || %{}, active)
      gap!(source, before, turned?, begun?)
      Linked.put!(source.id, Enum.flat_map(found, &elem(&1, 2)))
      watched? = take_states!(source, page[:states] || [], subscriptions, watches)

      if turned? or begun? or watched? or error != trouble or
           Enum.any?(found, fn {_record, readers, _outgoing} -> readers != [] end),
         do: changed(source.id)

      source
    end)
  end

  # A linked machine knows its count since the wish began. It never sees a filter's words.
  defp count!(echoes, there, active) do
    for {id, n} <- echoes,
        do: Repo.update_all(from(s in Subscription, where: s.id == ^id), inc: [echoes: n])

    for s <- active,
        n = there[s.wish_id],
        is_integer(n) and n != s.echoes,
        Linked.spoken?(s.filter),
        do:
          Repo.update_all(
            from(x in Subscription, where: x.id == ^s.id and x.wish_id == ^s.wish_id),
            set: [echoes: n]
          )
  end

  # The other machine forgot who listens, so what happened since the last answer may be lost. It
  # is over once somebody hears it again.
  defp gap!(%{id: id} = source, before, true, _begun?) do
    open? = source.gap_since != nil and source.gap_until == nil
    since = if open?, do: source.gap_since, else: before || DateTime.utc_now()

    Repo.update_all(from(s in Source, where: s.id == ^id),
      set: [gap_since: since, gap_until: nil]
    )
  end

  defp gap!(%{id: id}, _before, _turned?, true) do
    Repo.update_all(
      from(s in Source, where: s.id == ^id and not is_nil(s.gap_since) and is_nil(s.gap_until)),
      set: [gap_until: DateTime.utc_now()]
    )
  end

  defp gap!(_source, _before, _turned?, _begun?), do: :ok

  @doc "The time in which `source` may have missed something, for a week after it. nil without one."
  @spec gap(Source.t()) :: {DateTime.t(), DateTime.t() | nil} | nil
  def gap(%Source{gap_since: nil}), do: nil

  def gap(%Source{gap_since: since, gap_until: until}) do
    week = DateTime.add(DateTime.utc_now(), -@keep_days, :day)
    if until == nil or DateTime.after?(until, week), do: {since, until}
  end

  # What stands in a watched project goes into its rows here, with the page that brought it.
  defp take_states!(_source, [], _subscriptions, _watches), do: false

  defp take_states!(source, states, subscriptions, watches) do
    rows =
      if source.machine == "",
        do: Linked.put_states!(source.id, states, watches_here(source, subscriptions)),
        else: states

    taken =
      for %{wish_id: wish} = s <- subscriptions,
          link = watches[s.id],
          mine = for(row <- rows, wish in List.wrap(row["wishes"]), do: row),
          mine != [] do
        Sentry.Observe.take(link.id, link.home_gen, mine)
        s.id
      end

    turn_to!(taken, :starting, :active, :id)
    taken != []
  end

  # An event from a linked machine names the wishes it is for. One read here is for those that
  # were active before this page.
  defp for_it?(%{wishes: wishes}, subscription, _started), do: subscription.wish_id in wishes
  defp for_it?(_event, subscription, started), do: subscription.id not in started.subscriptions

  defp turn_to!([], _from, _to, _by), do: false

  defp turn_to!(ids, from, to, by) do
    {count, _} =
      Repo.update_all(
        from(s in Subscription, where: field(s, ^by) in ^ids and s.status == ^from),
        set: [status: to, updated_at: DateTime.utc_now()]
      )

    count > 0
  end

  defp unseen(source, events) do
    events = Enum.uniq_by(events, & &1.key)
    keys = Enum.map(events, & &1.key)

    seen =
      from(r in Record, where: r.source_id == ^source.id and r.key in ^keys, select: r.key)
      |> Repo.all()
      |> MapSet.new()

    Enum.reject(events, &(&1.key in seen))
  end

  # Only the read that started from this cursor moves it.
  defp move!(%Source{id: id, version: version} = source, cursor, trouble) do
    now = DateTime.utc_now()

    next = [
      cursor: cursor,
      version: version + 1,
      read_at: now,
      error: trouble,
      failed_reads: 0,
      failing_since: nil,
      wait_until: nil,
      updated_at: now
    ]

    case Repo.update_all(from(s in Source, where: s.id == ^id and s.version == ^version),
           set: next
         ) do
      {1, _} ->
        if source.failed_reads >= @failing_after,
          do: Repo.after_commit(&Attention.broadcast/0)

        struct!(source, next)

      {0, _} ->
        Repo.rollback(:moved)
    end
  end

  defp insert!([]), do: :ok

  defp insert!(found) do
    now = DateTime.utc_now()
    Repo.insert_all(Record, Enum.map(found, &elem(&1, 0)))

    matches =
      for {record, readers, _outgoing} <- found, reader <- still_active(readers) do
        %{
          id: id(),
          subscription_id: reader,
          record_id: record.id,
          delivery_id: Deliveries.join!(reader, now),
          inserted_at: now
        }
      end

    Repo.insert_all(Match, matches)
    :ok
  end

  defp still_active([]), do: []

  defp still_active(ids),
    do:
      Repo.all(from s in Subscription, where: s.id in ^ids and s.status == :active, select: s.id)

  @blank Map.new(~w(kind resource subject actor outside text url)a, &{&1, nil})

  defp record(source, event, wanted?) do
    kept = if wanted?, do: kept(event), else: @blank
    base = %{id: id(), source_id: source.id, key: event.key, at: event.at}
    base |> Map.put(:inserted_at, DateTime.utc_now()) |> Map.merge(kept)
  end

  # What goes to a linked machine, cut later since it still looks for words in the text.
  defp linked(event, words?),
    do: kept(event, if(words?, do: @linked_text_bytes, else: @text_bytes))

  # Words from outside: secrets are taken out before anything is cut, so half of one never
  # stays, and what cannot be screened is left out. A name with a finding goes as a whole.
  defp kept(event, text_bytes \\ @text_bytes) do
    names = Map.new(~w(resource subject actor url)a, &{&1, event[&1]})
    # One screening for all, since it runs a program. Only a finding asks for each name.
    clean? = clean?(names |> Map.values() |> Enum.reject(&is_nil/1) |> Enum.join("\n"))

    names
    |> Map.new(fn {field, name} ->
      {field, if(name && (clean? or clean?(name)), do: clip(name, @name_bytes))}
    end)
    |> Map.merge(%{
      kind: event.kind,
      outside: event[:outside?] != false,
      text: screened(event[:text], text_bytes)
    })
  end

  defp clean?(words), do: Secrets.screen(words) == :clean

  defp screened(nil, _bytes), do: nil

  defp screened(text, bytes) do
    case Secrets.screen(text) do
      :clean -> clip(text, bytes)
      {:found, findings} -> text |> Secrets.redact(findings) |> clip(bytes)
      {:error, _reason} -> nil
    end
  end

  defp clip(text, bytes) when byte_size(text) <= bytes, do: text
  defp clip(text, bytes), do: String.byte_slice(text, 0, bytes)

  defp heard(source_id) do
    from s in Subscription,
      join: source in assoc(s, :source),
      where: source.connected and s.source_id == ^source_id and s.status in ^@heard
  end

  # Text from outside goes to a place on this machine only, which knows how to mark it.
  defp gone({:sentry_link, id}), do: Sentry.gone(id)

  defp gone({type, id} = target) do
    Watches.gone(%Watches.Watch{target_type: type, target_id: id}) ||
      if(match?({:gone, _machine, _id}, Onward.where(target)), do: :moved_away)
  end

  defp why(:moved_away), do: "this thread moved to another machine"

  defp why(:crossing_closed),
    do: "work reaches a personal place only where this machine, and the link, serve both domains"

  defp why(:domain_changed), do: "this place moved to the other domain"
  defp why(:watch_stopped), do: "the watch of this Sentry project was stopped"
  defp why(:watch_moved), do: "another machine watches this Sentry project"
  defp why(reason), do: Watches.why(reason)

  @doc "Where `target` belongs now: its project's domain, and a thread's without one its login's."
  @spec domain(Watches.target()) :: :work | :personal
  def domain({:sentry_link, id}), do: Sentry.domain(id) || :work
  def domain({:thread, id}), do: id |> Threads.get() |> Threads.domain()
  def domain(target), do: ThreadGroups.domain(target) || :work

  @doc false
  def id, do: Ecto.UUID.generate(version: 7)
end
