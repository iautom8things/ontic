defmodule Ontic.Events.Home do
  @moduledoc """
  A login that another machine keeps (ontic.events.home), so that a second machine with the same
  login can read it one day. This module holds both ends.

  The machine that keeps a login has its cursor, the events seen and the wishes, and needs no
  login of its own. It decides when to read and asks a machine that has the login (`read/3`).
  That one answers (`tell_page/3`) and never reads the service by itself. Only the machine that
  keeps the login saves, so no two readers can wake a place twice.

  The owner gives a login away on the machine that has it (`give/2`), and only the machine named
  there may ask. The offer is made again until it is known to have arrived. Until then the login is
  read as before, and what both sides read then is told once, by its key.

  A login that nobody gave away is read by its own machine's clock, with no question over a link.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Events, Instances, Repo, Watches}
  alias Ontic.Events.{Filter, Lead, Linked, Message, Outgoing, Reader, Record}
  alias Ontic.Events.{Source, Subscription, Wish}
  alias Ontic.Jobs.{EventLead, EventPoll}

  @open [:starting, :active, :paused]
  @offer_ms 20_000
  # The other machine reads for up to @read_ms and then ends the step it is at.
  @page_ms 29_000
  @read_ms 12_000
  @page_events 200
  @page_bytes 400_000
  @most_keys 1_000
  @most_waiting 100
  @most_wanted 500
  # What of a filter the machine with the login needs for its question to the service.
  @spoken ~w(kinds resources)
  @asked @spoken ++ ~w(subjects readers)

  @type domain :: :work | :personal

  ## The machine with the login

  @doc """
  Gives the connected login of source `id` to the machine `home`, for the owner. `{:waiting, why}`
  says that it could not be reached, and the offer is made again each minute.
  """
  @spec give(String.t(), String.t()) :: :ok | {:waiting, String.t()} | {:error, String.t()}
  def give(id, home) do
    with {:ok, source} <- own(id),
         :ok <- free(source, home),
         {:ok, _peer} <- Linked.peer(home, source.domain),
         {:ok, principal} <- Events.principal(source) do
      set!(id, home: home, principal_id: principal)
      EventPoll.now(id)
      offer(id)
    end
  end

  @doc """
  Takes the login of source `id` back, so that this machine reads it by its own clock again.
  `:stays` says that another machine with the same login reads on for the machine that keeps it,
  and that the places here listen on there. `:returns` says that this one was the last. Then its
  cursor, wishes and what waits come back with an offer, so nothing is missed.
  """
  @spec take_back(String.t()) :: :ok | :stays | :returns | {:error, String.t()}
  def take_back(id) do
    case Repo.get(Source, id) do
      %Source{home: "" <> _ = home, given: true} = source when home != "" ->
        case ask_back(source, %{}) do
          {:ok, %{"returns" => true}} ->
            :returns

          {:ok, %{"stays" => true}} ->
            release!(source, false) && :stays

          {:ok, %{"gone" => true}} ->
            release!(source, true) && :ok

          {:ok, _other} ->
            {:error, "#{home} runs an Ontic that cannot give it back. Update it there."}

          {:error, _kind, why} ->
            {:error, why}
        end

      %Source{} = source ->
        # No offer arrived. One that is on its way finds nothing to give any more.
        set!(source.id, home: "", error: nil)
        Events.changed(source.id)
        :ok
    end
  end

  @doc """
  Source `id` is turned off here. If another machine keeps it, that one hears so, and with no
  other login the places here come back and wait. For a login that this machine keeps with other
  machines, those read on: `:stays`.
  """
  @spec leave(String.t()) :: :ok | :stays
  def leave(id) do
    source = Repo.get!(Source, id)

    cond do
      source.home != "" and source.given ->
        others? = match?({:ok, %{"stays" => true}}, ask_back(source, %{"off" => true}))
        release!(source, not others?)

      source.home != "" ->
        set!(id, home: "")
        :ok

      Repo.exists?(from r in Reader, where: r.source_id == ^id and r.machine == "") ->
        if Lead.drop(source, "") == :ok, do: :stays, else: :ok

      true ->
        :ok
    end
  end

  @doc "This machine's own login is turned on, and `source` is kept here for others that have it."
  @spec join(Source.t()) :: Source.t()
  def join(%Source{given: true, reader: "" <> _ = reader} = source) when reader != "" do
    # It went back to its machine before. Here it begins anew.
    anew = [home: "", given: false, reader: "", preferred: "", cursor: %{}]
    Repo.update!(Ecto.Changeset.change(source, anew))
  end

  def join(source) do
    if Lead.shared?(source.id) do
      reader!(source, "", source.login)
      EventLead.start(source.id)
      Events.changed(source.id)
    end

    source
  end

  defp ask_back(source, more) do
    params =
      Map.merge(more, %{
        "back" => true,
        "provider" => source.provider,
        "workspace" => source.workspace,
        "login" => source.login
      })

    Linked.request(source.home, source.domain, "/events/offer", params, @offer_ms)
  end

  # The places here start anew when they come back without the cursor.
  defp release!(source, places?) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        Events.lock!()
        there = there(source)

        if places? and there do
          move!(there.id, source.id)
          anew = from s in Subscription, where: s.source_id == ^source.id and s.status == :active
          Repo.update_all(anew, set: [status: :starting, updated_at: DateTime.utc_now()])
          set!(there.id, connected: false, cursor: %{}, error: nil)
          EventPoll.stop(there.id)
          Events.changed(there.id)
        end

        set!(source.id, home: "", given: false, cursor: %{}, error: nil)
        if Events.wanted?(source.id), do: EventPoll.now(source.id)
        Events.changed(source.id)
      end)

    :ok
  end

  defp own(id) do
    case Repo.get(Source, id) do
      %Source{machine: "", reader: "", connected: true} = source -> {:ok, source}
      _none -> {:error, "That login is not connected on #{Instances.name()}."}
    end
  end

  defp free(%{home: other}, home) when other not in ["", home],
    do: {:error, "#{other} has this login already."}

  defp free(%{places: places}, _home) when places != %{},
    do: {:error, "A machine watches a whole project through this login, so it has to stay here."}

  defp free(_source, _home), do: :ok

  # Work for a personal place goes only over a link that serves both.
  defp uncrossed(%{id: id}, machine) do
    crossing =
      from s in Subscription, where: s.source_id == ^id and s.status in ^@open and s.crossing

    if Repo.exists?(crossing) and not Linked.serves_both?(machine),
      do:
        {:error,
         "A watch brings work from this login to a personal place, and the link to #{machine} is not for both."},
      else: :ok
  end

  @doc """
  Whether the login of `source`, one of a linked machine or a map like it, is on this machine and
  only kept by that one. Without a workspace any login of the service counts.
  """
  @spec given_here?(map()) :: boolean()
  def given_here?(%{machine: machine, provider: provider, workspace: workspace}) do
    given =
      from s in Source,
        where: s.machine == "" and s.home == ^machine and s.given and s.connected,
        where: s.provider == ^(provider || "")

    given = if workspace, do: from(s in given, where: s.workspace == ^workspace), else: given
    machine != "" and Repo.exists?(given)
  end

  @doc "Offers the login of source `id` once more, when it was given away and has not arrived."
  @spec offer(String.t()) :: :ok | {:waiting, String.t()} | {:error, String.t()}
  def offer(id) do
    case Repo.get(Source, id) do
      %Source{home: "" <> _ = home, given: false, connected: true} = source when home != "" ->
        source |> sent() |> answered(source)

      _settled ->
        :ok
    end
  end

  defp sent(source) do
    waiting =
      from o in Outgoing,
        where: o.source_id == ^source.id and o.machine == ^source.home,
        order_by: o.inserted_at,
        limit: @most_waiting + 1

    case Repo.all(waiting) do
      rows when length(rows) > @most_waiting ->
        {:error, :late, "#{source.home} has not fetched yet what waits for it here."}

      rows ->
        Linked.request(
          source.home,
          source.domain,
          "/events/offer",
          state(source, rows),
          @offer_ms
        )
    end
  end

  # What is read here after this goes to the places here, and the other machine reads it again.
  defp state(source, rows) do
    day = DateTime.add(DateTime.utc_now(), -1, :day)

    keys =
      Repo.all(
        from r in Record,
          where: r.source_id == ^source.id and r.inserted_at > ^day,
          order_by: [desc: r.at],
          limit: @most_keys,
          select: [r.key, r.at]
      )

    %{
      "provider" => source.provider,
      "workspace" => source.workspace,
      "login" => source.login,
      # Kept here for that machine, so it goes back to where it came from.
      "returns" => source.reader != "",
      "principal" => source.principal_id,
      "cursor" => source.cursor,
      "direct" => source.include_direct,
      "wait_until" => source.wait_until,
      "keys" => keys,
      "wishes" => own_wishes(source) ++ wishes(source),
      "waiting" => Linked.rows(rows, source, source.home)
    }
  end

  defp own_wishes(source) do
    for s <- Repo.all(from s in Subscription, where: s.source_id == ^source.id),
        s.status in [:starting, :active],
        do: %{
          "machine" => "",
          "wish" => s.wish_id,
          "filter" => Map.take(s.filter, @spoken),
          "text" => source.outside_text or Map.has_key?(s.filter, "text_any"),
          "status" => s.status,
          "echoes" => s.echoes
        }
  end

  defp wishes(source) do
    for w <- Linked.wished(source.id),
        w.machine != source.home,
        do: %{
          "machine" => w.machine,
          "wish" => w.wish,
          "filter" => w.filter,
          "text" => w.text,
          "status" => w.status,
          "echoes" => w.echoes
        }
  end

  defp answered({:ok, %{"login" => "" <> _ = login}}, source), do: given!(source.id, login)

  defp answered({:ok, _other}, source),
    do: {:waiting, "#{source.home} gave an answer Ontic does not understand."}

  # It may have arrived, or may tomorrow.
  defp answered({:error, kind, why}, _source) when kind in [:offline, :late], do: {:waiting, why}

  # Two offers can be on their way at once. Once one arrived, no other answer takes it back.
  defp answered({:error, _refused, why}, source) do
    waits = from s in Source, where: s.id == ^source.id and not s.given
    set = [home: "", error: why, updated_at: DateTime.utc_now()]

    case Repo.update_all(waits, set: set, inc: [version: 1]) do
      {1, _} -> {:error, why}
      {0, _} -> :ok
    end
  end

  # The other machine has it: the places here now listen to it there, under `login`.
  defp given!(id, login) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        Events.lock!()

        case Repo.get!(Source, id) do
          %{given: true} ->
            :ok

          %{home: home} = source ->
            there = there!(source, home, login)
            move!(id, there.id)
            Repo.delete_all(from w in Wish, where: w.source_id == ^id and w.machine == ^home)
            Repo.delete_all(from o in Outgoing, where: o.source_id == ^id and o.machine == ^home)
            set!(id, given: true, cursor: %{}, error: nil, wait_until: nil)
            Repo.delete_all(from r in Reader, where: r.source_id == ^id)
            EventPoll.stop(id)
            if Events.wanted?(there.id), do: EventPoll.now(there.id)
            Events.changed(id)
            Events.changed(there.id)
        end
      end)

    :ok
  end

  # The source here of a login that `machine` has.
  defp there!(source, machine, login) do
    key = [
      provider: source.provider,
      workspace: source.workspace,
      login: Linked.kept_login(login, machine),
      domain: source.domain,
      machine: machine
    ]

    (Repo.get_by(Source, key) || struct!(Source, key))
    |> Ecto.Changeset.change(connected: true, outside_text: source.outside_text)
    |> Repo.insert_or_update!()
  end

  # The subscriptions go on as they are, with what they heard, so nothing is told again.
  defp move!(from, to) do
    known = from r in Record, where: r.source_id == ^to, select: r.key

    Repo.update_all(
      from(r in Record, where: r.source_id == ^from and r.key not in subquery(known)),
      set: [source_id: to]
    )

    Repo.update_all(
      from(s in Subscription, where: s.source_id == ^from and s.status in ^@open),
      set: [source_id: to]
    )
  end

  # A read that still runs from the version before saves nothing more.
  defp set!(id, set) do
    set = [{:updated_at, DateTime.utc_now()} | set]
    Repo.update_all(from(s in Source, where: s.id == ^id), set: set, inc: [version: 1])
  end

  @doc """
  Goes on with the subscriptions of `source`, the login of a linked machine, at the machine that
  keeps it now, under `login`.
  """
  @spec follow(Source.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def follow(source, machine, login) do
    with {:ok, to} <- kept_at(source, machine, login) do
      {:ok, :ok} =
        Repo.transaction(fn ->
          Events.lock!()
          to = with %Source{id: nil} <- to, do: there!(source, machine, login)
          move!(source.id, to.id)
          set!(source.id, connected: false, cursor: %{}, error: nil)
          EventPoll.stop(source.id)
          EventPoll.now(to.id)
          Events.changed(source.id)
          Events.changed(to.id)
        end)

      :ok
    end
  end

  defp kept_at(source, machine, login) do
    if machine == Instances.name() do
      key = [machine: "", login: login, connected: true] ++ service(source)

      case Repo.get_by(Source, key) do
        nil -> {:error, "#{Instances.name()} does not keep that login."}
        kept -> {:ok, kept}
      end
    else
      with {:ok, _peer} <- Linked.peer(machine, source.domain),
           :ok <- uncrossed(source, machine),
           do: {:ok, %Source{}}
    end
  end

  defp service(source),
    do: [provider: source.provider, workspace: source.workspace, domain: source.domain]

  @doc "The name under which the machine that keeps the login of `source` has it, once it was given."
  @spec login_there(Source.t()) :: String.t() | nil
  def login_there(source), do: with(%Source{} = there <- there(source), do: Linked.login(there))

  @doc "The source here that hears `source`, which was given away, from the machine that keeps it."
  @spec there(Source.t()) :: Source.t() | nil
  def there(%Source{home: home} = source) do
    kept = Repo.all(from s in Source, where: ^([machine: home] ++ service(source)))
    Enum.max_by(kept, & &1.updated_at, DateTime, fn -> nil end)
  end

  @doc """
  Reads the login for the machine `name`, which keeps it: at most a few seconds, from the cursor it
  sent. Its question names the login, whose it is, what is wanted and the cursor. A cursor that
  this machine did not give out last is begun anew, without the marks that belong to one login.
  """
  @spec tell_page(String.t(), domain(), map()) :: {:ok, map()} | {:error, String.t()}
  def tell_page(name, domain, params) do
    with :ok <- awake(),
         {:ok, source} <- kept_by(name, domain, params),
         {:ok, wanted} <- wanted(params["wanted"]),
         {:ok, principal, cursor} <- begun(params),
         :ok <- Events.directs_allowed(source, wanted) do
      # The question itself says that the offer arrived.
      if not source.given and is_binary(params["as"]), do: given!(source.id, params["as"])
      account = %{workspace: source.workspace, login: source.login, principal: principal}
      text? = params["text"] == true

      lock = {{__MODULE__, source.id}, self()}

      case :global.trans(
             lock,
             fn -> page(source, account, wanted, cursor, text?) end,
             [node()],
             0
           ) do
        :aborted -> {:error, "#{Instances.name()} still reads that login."}
        page -> {:ok, page}
      end
    end
  end

  @doc """
  Whether this machine can read the login for the machine `name`, which keeps it. A plain question
  only shows that it is there. With `probe` mcpd says whether the login is ready and whose it is,
  and the service whether it shows the places of `wanted`.
  """
  @spec tell_ready(String.t(), domain(), map()) :: {:ok, map()} | {:error, String.t()}
  def tell_ready(name, domain, params) do
    with :ok <- awake(),
         {:ok, source} <- kept_by(name, domain, params) do
      wanted = Enum.filter(list(params["wanted"]), &asked?/1)
      {:ok, ready(source, params["principal"], params["probe"] == true, wanted)}
    end
  end

  @doc "The same for a login of this machine that it keeps itself."
  @spec ready(Source.t(), String.t() | nil, boolean(), [map()]) :: map()
  def ready(_source, _principal, false, _wanted), do: %{}

  def ready(source, principal, true, wanted) do
    with {:same, {:ok, ^principal}} <- {:same, Events.principal(%{source | reader: ""})},
         :ok <- Events.directs_allowed(source, wanted),
         :ok <- Events.shows(source, principal, wanted) do
      %{"ready" => true}
    else
      {:same, {:ok, _other}} -> %{"signed_out" => "Somebody else is signed in there."}
      {:same, {:error, why}} -> %{"signed_out" => why}
      {:error, why} -> %{"unfit" => why}
    end
  end

  # A stage copy and one that still starts read nothing.
  defp awake,
    do:
      if(Watches.ready?(),
        do: :ok,
        else: {:error, "#{Instances.name()} does not read services now."}
      )

  # The same answer for a login that is not here, not on, of the other domain or not given to `name`.
  defp kept_by(name, domain, %{
         "provider" => "" <> _ = provider,
         "workspace" => "" <> _ = workspace,
         "login" => "" <> _ = login
       }) do
    key = [provider: provider, workspace: workspace, login: login, domain: domain]

    case Repo.get_by(Source, [machine: "", home: name, connected: true] ++ key) do
      nil -> {:error, "That login is not connected on #{Instances.name()}."}
      source -> {:ok, source}
    end
  end

  defp kept_by(_name, _domain, _params), do: {:error, "Name the provider, workspace and login."}

  defp begun(%{"principal" => "" <> _ = principal, "cursor" => %{} = cursor}),
    do: {:ok, principal, cursor}

  defp begun(_params), do: {:error, "Say whose login it is, and from where to read."}

  defp wanted([_ | _] = list) when length(list) <= @most_wanted do
    if Enum.all?(list, &asked?/1),
      do: {:ok, list},
      else: {:error, "A filter here holds lists of kinds, resources and subjects."}
  end

  defp wanted(_other), do: {:error, "Say what is wanted, #{@most_wanted} filters at most."}

  defp asked?(%{} = filter) do
    Enum.all?(filter, fn {field, values} ->
      field in @asked and is_list(values) and values != [] and Enum.all?(values, &is_binary/1)
    end)
  end

  defp asked?(_other), do: false

  defp page(source, account, wanted, cursor, text?) do
    mark = mark(cursor)
    cursor = if source.cursor["gave"] == mark, do: cursor, else: Events.restart(source, cursor)
    until = now_ms() + @read_ms
    found = steps(&Events.ask_page(source, account, wanted, &1), cursor, until, [], [])
    cursor = found.cursor |> Jason.encode!() |> Jason.decode!()

    Repo.update_all(from(s in Source, where: s.id == ^source.id),
      set: [cursor: %{"gave" => mark(cursor)}]
    )

    %{
      "events" => found.events |> Enum.map(&row(&1, wanted, text?)) |> fitted(),
      "states" => found.states,
      "cursor" => cursor,
      "more" => found.more?,
      "trouble" => found[:trouble],
      "error" => found[:error],
      "wait" => found[:wait],
      "sign_in" => found[:sign_in] == true
    }
  end

  defp steps(read, cursor, until, events, states) do
    found = %{cursor: cursor, events: events, states: states, more?: false}

    case read.(cursor) do
      {:ok, page} ->
        events = events ++ page.events
        states = states ++ (page[:states] || [])

        if page.more? and now_ms() < until and length(events) < @page_events,
          do: steps(read, page.cursor, until, events, states),
          else: %{
            cursor: page.cursor,
            events: events,
            states: states,
            more?: page.more?,
            trouble: page[:trouble]
          }

      {:error, why} ->
        Map.put(found, :error, why)

      {:sign_in, why} ->
        Map.merge(found, %{error: why, sign_in: true})

      {:wait, seconds, why} ->
        Map.merge(found, %{error: why, wait: seconds})
    end
  end

  # An event that nobody wants gives its key alone, so that it is not told later.
  defp row(event, wanted, text?) do
    named = %{"key" => event.key, "at" => DateTime.to_iso8601(event.at), "kind" => event.kind}

    if Enum.any?(wanted, &Filter.match?(Map.take(&1, @spoken), event)) do
      row = event |> Events.over_a_link() |> Map.new(fn {k, v} -> {to_string(k), v} end)

      # What the other machine needs to match it as this one did.
      marks = %{
        "direct" => event[:direct?] == true,
        "echo" => event[:echo?] == true,
        "asked_only" => event[:asked_only?] == true,
        "withheld" => event[:withheld?] == true,
        "places" => event[:places] || []
      }

      row = row |> Map.merge(named) |> Map.merge(marks)
      own? = text? or Message.unread?(row["text"])
      if row["outside"] and not own?, do: Map.delete(row, "text"), else: row
    else
      named
    end
  end

  # An answer over an open line holds 512 KiB.
  defp fitted(rows) do
    Enum.find_value([4_000, 1_500, 400], fn bytes ->
      rows = for row <- rows, do: cut(row, bytes)
      if bytes == 400 or byte_size(Jason.encode!(rows)) <= @page_bytes, do: rows
    end)
  end

  defp cut(%{"text" => "" <> _ = text} = row, bytes) when byte_size(text) > bytes,
    do: %{row | "text" => String.byte_slice(text, 0, bytes)}

  defp cut(row, _bytes), do: row

  defp mark(cursor) do
    text = :erlang.term_to_binary(cursor, [:deterministic])
    Base.encode16(:crypto.hash(:sha256, text), case: :lower)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  ## The machine that keeps the login

  @doc """
  Takes the login that the machine `name` offers, with its cursor and the wishes for it, and
  answers its name here. Another machine that has the same person's login joins the first.
  """
  @spec take(String.t(), domain(), map()) :: {:ok, map()} | {:error, String.t()}
  def take(name, domain, %{"back" => true} = params), do: give_back(name, domain, params)

  def take(name, domain, params) do
    with :ok <- awake(),
         :ok <- served(domain),
         {:ok, offer} <- offered(params),
         {:ok, kept} <- kept(offer, name, domain) do
      old = Repo.get_by(Source, old(name, domain, offer))
      if old, do: Events.heard_there(old, offer.waiting)

      {:ok, source} =
        Repo.transaction(fn ->
          Events.lock!()
          kept = again(kept, offer)
          source = keep!(kept, name, offer)

          if source.reader != "" or Lead.shared?(source.id),
            do: reader!(source, name, offer.login)

          if old, do: move!(old.id, source.id)
          if old, do: set!(old.id, connected: false, cursor: %{}, error: nil)
          if kept.id == nil or not kept.connected or kept.given, do: keys!(source, offer.keys)
          for wish <- offer.wishes, do: wish!(source, name, domain, wish)
          if Events.wanted?(source.id), do: EventPoll.now(source.id)
          EventLead.start(source.id)
          if old, do: Events.changed(old.id)
          Events.changed(source.id)
          source
        end)

      Events.used!()
      {:ok, %{"login" => source.login}}
    end
  end

  # The machine `name` wants its login back, or turned it off there.
  defp give_back(name, domain, %{"provider" => p, "workspace" => w, "login" => l} = params)
       when is_binary(p) and is_binary(w) and is_binary(l) do
    kept =
      from s in Source,
        join: r in Reader,
        on: r.source_id == s.id,
        where: r.machine == ^name and r.login == ^l and not s.given,
        where: s.machine == "" and s.provider == ^p and s.workspace == ^w and s.domain == ^domain

    with %Source{} = source <- Repo.one(kept),
         :last <- Lead.drop(source, name) do
      if params["off"] == true do
        Repo.delete_all(from r in Reader, where: r.source_id == ^source.id)
        Events.disconnect(source.id)
        {:ok, %{"gone" => true}}
      else
        set!(source.id, home: name)
        EventPoll.now(source.id)
        {:ok, %{"returns" => true}}
      end
    else
      :ok -> {:ok, %{"stays" => true}}
      nil -> {:ok, %{"gone" => true}}
    end
  end

  defp give_back(_name, _domain, _params),
    do: {:error, "Name the provider, workspace and login."}

  defp served(domain) do
    if domain in Instances.local_domains(),
      do: :ok,
      else: {:error, "#{Instances.name()} is not for #{domain}."}
  end

  defp offered(
         %{
           "provider" => "" <> _ = provider,
           "workspace" => "" <> _ = workspace,
           "login" => "" <> _ = login,
           "principal" => "" <> _ = principal,
           "cursor" => %{} = cursor
         } = params
       ) do
    {:ok,
     %{
       provider: provider,
       workspace: workspace,
       login: login,
       principal: principal,
       cursor: cursor,
       direct: params["direct"] == true,
       returns?: params["returns"] == true,
       wait_until: time(params["wait_until"]),
       keys:
         for([key, at] when is_binary(key) <- list(params["keys"]), at = time(at), do: {key, at}),
       wishes:
         for(
           %{"machine" => m, "filter" => %{} = f} = w when is_binary(m) <- list(params["wishes"]),
           {:ok, id} <- [Ecto.UUID.cast(w["wish"])],
           do: %{
             machine: m,
             wish: id,
             filter: Map.take(f, @spoken),
             text: w["text"] == true,
             status: if(w["status"] == "active", do: :active, else: :starting),
             echoes: if(is_integer(w["echoes"]), do: w["echoes"], else: 0)
           }
         ),
       waiting: list(params["waiting"])
     }}
  end

  defp offered(_params),
    do: {:error, "The offer has to name the service, the login, whose it is and its cursor."}

  defp list(list) when is_list(list), do: list
  defp list(_other), do: []

  defp time("" <> _ = text) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(text),
         do: %{at | microsecond: {elem(at.microsecond, 0), 6}},
         else: (_no_time -> nil)
  end

  defp time(_other), do: nil

  # The source here for this person's login: the one that is kept already, or a new one.
  defp kept(offer, name, domain) do
    key = [machine: "", provider: offer.provider, workspace: offer.workspace, domain: domain]
    here = Repo.all(from s in Source, where: ^key)
    on = Enum.filter(here, & &1.connected)
    same = Enum.find(here, &(&1.login == offer.login))

    cond do
      not Events.service?(offer.provider) ->
        {:error, "#{Instances.name()} does not know #{offer.provider}. Update it there."}

      back = Enum.find(on, &(&1.given and &1.home == name and &1.principal_id == offer.principal)) ->
        {:ok, back}

      offer.returns? ->
        {:error, "#{Instances.name()} gave no such login away."}

      gone = Enum.find(on, &(&1.home != "")) ->
        {:error, "#{Instances.name()} gave a login of #{offer.workspace} to #{gone.home} itself."}

      kept = Enum.find(on, &(Events.principal(&1) == {:ok, offer.principal})) ->
        {:ok, kept}

      same && same.connected ->
        {:error, "#{offer.login} is somebody else on #{Instances.name()}."}

      true ->
        {:ok, same || struct!(Source, key ++ [login: offer.login])}
    end
  end

  # Two offers can come at once. The second one finds what the first one made.
  defp again(%Source{id: nil} = new, offer) do
    key = Map.take(new, [:machine, :provider, :workspace, :login, :domain])
    Repo.get_by(Source, [principal_id: offer.principal] ++ Map.to_list(key)) || new
  end

  defp again(%Source{id: id}, _offer), do: Repo.get!(Source, id)

  # It comes back: a login of this machine, or one that was kept here before.
  defp keep!(%Source{given: true} = source, name, offer) do
    kept = if source.reader == "", do: [], else: [reader: name, preferred: name]

    set = [
      home: "",
      given: false,
      cursor: offer.cursor,
      wait_until: offer.wait_until,
      error: nil,
      version: source.version + 1
    ]

    Repo.update!(Ecto.Changeset.change(source, kept ++ set))
  end

  # One that is kept already goes on from its own cursor.
  defp keep!(%Source{id: id, connected: true} = source, _name, offer) when id != nil do
    set!(id, principal_id: offer.principal)
    # This machine's own login is one of them from now on.
    if source.reader == "" and not Lead.shared?(id), do: reader!(source, "", source.login)
    source
  end

  defp keep!(source, name, offer) do
    source
    |> Ecto.Changeset.change(
      connected: true,
      reader: name,
      preferred: name,
      principal_id: offer.principal,
      cursor: offer.cursor,
      version: source.version + 1,
      include_direct: offer.direct,
      wait_until: offer.wait_until,
      error: nil
    )
    |> Repo.insert_or_update!()
  end

  defp reader!(source, name, login) do
    Repo.insert!(%Reader{source_id: source.id, machine: name, login: login},
      on_conflict: {:replace, [:login, :updated_at]},
      conflict_target: [:source_id, :machine]
    )
  end

  defp old(name, domain, offer),
    do: [
      machine: name,
      provider: offer.provider,
      workspace: offer.workspace,
      login: Linked.kept_login(offer.login, name),
      domain: domain,
      connected: true
    ]

  # What the other machine has seen, so that the first read here tells none of it again.
  defp keys!(source, keys) do
    now = DateTime.utc_now()

    rows =
      for {key, at} <- Enum.uniq_by(keys, &elem(&1, 0)) do
        %{id: Events.id(), source_id: source.id, key: key, at: at, inserted_at: now}
      end

    Repo.insert_all(Record, rows, on_conflict: :nothing, conflict_target: [:source_id, :key])
  end

  # A machine that this one has no link with for the domain can fetch nothing here.
  defp wish!(source, name, domain, %{machine: machine} = wish) do
    machine = if machine == "", do: name, else: machine

    if machine != Instances.name() and match?({:ok, _peer}, Linked.peer(machine, domain)) do
      now = DateTime.utc_now()
      row = %{wish | machine: machine} |> Map.merge(%{source_id: source.id, asked_at: now})

      Repo.insert!(struct!(Wish, row),
        on_conflict: :nothing,
        conflict_target: [:source_id, :machine, :wish]
      )
    end
  end

  @doc "The login of `source`, which is kept here, on the machine that reads it."
  @spec login(Source.t()) :: map()
  def login(%Source{reader: machine} = source) do
    reader = Repo.get_by!(Reader, source_id: source.id, machine: machine)

    %{
      machine: machine,
      login: reader.login,
      provider: source.provider,
      workspace: source.workspace
    }
  end

  @doc """
  Asks the machine that reads `source` for what `wanted` may match, as an adapter's page
  (`c:Ontic.Events.Provider.read/3`). A read that ended in the middle also has `stop`, the error
  to save after what came before it. `text?` says that a place looks for words or tells its agents
  what outside authors wrote.
  """
  @spec read(Source.t(), [Filter.t()], boolean()) ::
          {:ok, map()}
          | {:error | :sign_in, String.t()}
          | {:wait, pos_integer(), String.t()}
  def read(source, wanted, text?) do
    login = login(source)

    params = %{
      "provider" => source.provider,
      "workspace" => source.workspace,
      "login" => login.login,
      "as" => source.login,
      "principal" => source.principal_id,
      "wanted" => wanted |> Enum.map(&Map.take(&1, @asked)) |> Enum.uniq(),
      "cursor" => source.cursor,
      "text" => text?
    }

    case Linked.request(source.reader, source.domain, "/events/page", params, @page_ms) do
      {:ok, %{"events" => rows, "cursor" => %{} = cursor} = answer} when is_list(rows) ->
        stop = stop(answer)
        events = Enum.flat_map(rows, &Linked.event/1)

        if stop && events == [] && cursor == source.cursor,
          do: stop,
          else:
            {:ok,
             %{
               events: events,
               states: Enum.flat_map(list(answer["states"]), &state/1),
               cursor: cursor,
               more?: answer["more"] == true and stop == nil,
               trouble: if(is_binary(answer["trouble"]), do: answer["trouble"]),
               stop: stop
             }}

      {:ok, _other} ->
        {:error, "#{source.reader} gave an answer Ontic does not understand."}

      {:error, _kind, why} ->
        {:error, why}
    end
  end

  defp stop(%{"error" => "" <> _ = why, "wait" => seconds})
       when is_integer(seconds) and seconds > 0,
       do: {:wait, seconds, why}

  defp stop(%{"error" => "" <> _ = why, "sign_in" => true}), do: {:sign_in, why}
  defp stop(%{"error" => "" <> _ = why}), do: {:error, why}
  defp stop(_answer), do: nil

  defp state(%{"kind" => k, "resource" => r, "subject" => s, "facts" => %{} = facts})
       when is_binary(k) and is_binary(r) and is_binary(s),
       do: [%{kind: k, resource: r, subject: s, facts: facts}]

  defp state(_not_whole), do: []
end
