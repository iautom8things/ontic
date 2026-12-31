defmodule OnticWeb.LinkedSubscriptions do
  @moduledoc """
  What agents of linked machines subscribed to, on /watches (ontic.web.shell.req.linked_watches).

  `OnticWeb.Peer.EventsController` answers with `answer/2`, `matches/2` and `run/2`, in the domains
  the link serves. `read/2`, `heard/1` and `act/2` ask it from the other side. What comes back has the
  shape `OnticWeb.WatchesLive` gives its own rows, with the machine's name as `instance` and an id
  that names the machine too, so the same components draw both.

  This is for the owner's page alone. No snapshot and no tool of an agent holds any of it.
  """
  alias Ontic.{Events, Instances, Repo, Threads}
  alias Ontic.Events.{Delivery, Filter, Match, Record, Source, Subscription}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Projects.Shared
  alias Ontic.Watches.Watch
  alias OnticWeb.{LinkedAsk, LinkedSchedules, WakePlaces}

  import LinkedAsk, only: [struct_of: 3]

  @path "/peer/v1/operator/events"
  @what "subscriptions"

  @subscription ~w(status end_reason ended_at muted_until expires_at crossing echoes inserted_at)a
  @source ~w(provider workspace login domain machine connected error read_at wait_until
             outside_text include_direct gap_since gap_until)a
  @delivery ~w(kind status due_at reason)a
  @record ~w(at kind resource subject actor outside text url)a

  ## The machine that answers

  @doc """
  The subscriptions here that a link for `domains` shares, each with its place, its source and
  what it heard since `today`, as JSON-ready maps.
  """
  @spec answer([:work | :personal], DateTime.t()) :: map()
  def answer(domains, today) do
    shared = shared(Events.list(), domains)
    heard = Events.heard_of(Enum.map(shared, & &1.id), today)
    places = WakePlaces.read(Enum.map(shared, &place/1))
    one = if match?([_one], Enum.uniq(domains)), do: hd(domains)
    unnamed = Shared.unnamed(one, for({_key, %{by: %{key: id}}} <- places, do: id))

    %{
      "subscriptions" =>
        for s <- shared do
          s |> row_json(places[place(s)], unnamed) |> Map.put("heard", heard_json(heard[s.id]))
        end
    }
  end

  @doc "The domain of each open subscription here that a link for `domains` shares."
  @spec open_domains([:work | :personal]) :: [:work | :personal]
  def open_domains(domains) do
    if Events.used?(),
      do: for(s <- shared(Events.list(), domains), s.status != :ended, do: s.source.domain),
      else: []
  end

  # A link shares what is of its domain at both ends: the login that speaks and the place that hears.
  defp shared(subscriptions, domains) do
    subscriptions = Enum.filter(subscriptions, &(&1.source.domain in domains))

    case Enum.uniq(domains) do
      [only] -> Enum.filter(subscriptions, &(&1.id in places_of(subscriptions, only)))
      _both -> subscriptions
    end
  end

  # A thread is of its project, else of its login, as its row in the sidebar over there is. Agents
  # and workers follow the rule of the watches that wake them.
  defp places_of(subscriptions, only) do
    {threads, others} = Enum.split_with(subscriptions, &(&1.target_type == :thread))

    watches =
      for s <- others,
          do: %Watch{
            id: s.id,
            target_type: s.target_type,
            target_id: s.target_id,
            domain: s.source.domain
          }

    of_threads =
      for s <- threads,
          thread = Threads.get(s.target_id),
          Threads.domain(thread) == only,
          do: s.id

    of_threads ++ Map.keys(LinkedSchedules.domains(watches, [only]))
  end

  defp place(%{target_type: type, target_id: id}), do: {type, id}

  defp row_json(s, place, unnamed) do
    %{
      "id" => s.id,
      "subscription" => Map.take(s, @subscription),
      "filter" => s.filter,
      "source" => Map.take(s.source, @source),
      "title" => place.title,
      "name" => place.name,
      "agent" =>
        if(by = place.by, do: if(by.key not in unnamed, do: Map.take(by, [:slug, :name]))),
      "mark" =>
        with(
          %{shape: shape, hue: hue} <- place.mark,
          do: %{shape: shape, hue: hue},
          else: (_ -> nil)
        ),
      "thread" => place.path && String.replace_prefix(place.path, "/chat/", "")
    }
  end

  defp heard_json(heard),
    do: %{heard | delivery: heard.delivery && Map.take(heard.delivery, @delivery)}

  @doc "What the subscription `id` here matched last, for a link for `domains`."
  @spec matches(String.t(), [:work | :personal]) :: {:ok, map()} | {:error, String.t()}
  def matches(id, domains) do
    with {:ok, s} <- find(id, domains) do
      {:ok,
       %{
         "matches" =>
           for %{match: match, turn: turn} <- Events.matches(s.id) do
             %{
               "id" => match.id,
               "record" => Map.take(match.record, @record),
               "delivery" => match.delivery && Map.take(match.delivery, @delivery),
               "turn" => turn
             }
           end
       }}
    end
  end

  @doc """
  Does what the owner asked for from a linked machine: `action` is pause, resume, end or change,
  which takes `filter`, `muted_until` and `expires_at` as `Ontic.Events.update/4` does and answers
  the filter there is now. One that the link does not share reads as gone.
  """
  @spec run(map(), [:work | :personal]) :: {:ok, map()} | {:error, String.t()}
  def run(%{"id" => id, "action" => "change"} = params, domains) when is_binary(id) do
    with {:ok, s} <- find(id, domains),
         {:ok, changes} <- changes(params),
         {:ok, now} <- Events.update(place(s), :owner, s.id, changes),
         do: {:ok, %{"filter" => now.filter}}
  end

  def run(%{"id" => id, "action" => action}, domains) when is_binary(id) do
    with {:ok, s} <- find(id, domains),
         {:ok, _done} <- do_it(action, place(s), s.id),
         do: {:ok, %{}}
  end

  def run(_params, _domains), do: {:error, "Name a subscription, and what to do."}

  defp do_it("pause", target, id), do: Events.pause(target, id)
  defp do_it("resume", target, id), do: Events.resume(target, id)
  defp do_it("end", target, id), do: Events.unsubscribe(target, id)
  defp do_it(_other, _target, _id), do: {:error, "#{Instances.name()} cannot do that."}

  defp changes(params) do
    filter = params["filter"] || %{}

    times =
      for {field, key} <- [muted_until: "muted_until", expires_at: "expires_at"],
          is_map_key(params, key),
          do: {field, Ecto.Type.cast(:utc_datetime_usec, params[key])}

    if is_map(filter) and Enum.all?(filter, &texts?(elem(&1, 1))) and
         Enum.all?(times, &match?({_field, {:ok, _time}}, &1)),
       do:
         {:ok, Map.new([{:filter, filter} | for({field, {:ok, at}} <- times, do: {field, at})])},
       else: {:error, "Send each field of the filter as a list of texts, and times in ISO 8601."}
  end

  defp texts?(values), do: is_list(values) and Enum.all?(values, &is_binary/1)

  defp find(id, domains) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Subscription{} = s <- Repo.get(Subscription, id),
         [s] <- [s] |> Events.with_source() |> shared(domains) do
      {:ok, s}
    else
      _none -> {:error, "That is not there any more."}
    end
  end

  ## The machine that asks

  @doc "Every linked machine, with nil when it can be asked now, else why its rows are not here."
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines, do: LinkedAsk.machines("subscriptions", @what, @what)

  @doc "The subscriptions of the machine `name`, with what came since `today`, or why there are none."
  @spec read(String.t(), DateTime.t()) :: {:ok, [map()]} | {:error, String.t()}
  def read(name, today) do
    with %{allowed_domains: domains} <- Store.get(name),
         {:ok, body} <- LinkedAsk.get(name, @path, since: DateTime.to_iso8601(today)) do
      {:ok,
       for(json <- List.wrap(body["subscriptions"]), row <- row(name, domains, json), do: row)}
    else
      nil -> {:error, LinkedAsk.away(name, @what)}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, @what)}
    end
  end

  @doc "What the subscription of `row` matched last, as `Ontic.Events.matches/1`."
  @spec heard(map()) :: {:ok, [map()]} | {:error, String.t()}
  def heard(%{instance: name, remote_id: id}) do
    case LinkedAsk.get(name, "#{@path}/#{id}") do
      {:ok, body} ->
        {:ok, for(json <- List.wrap(body["matches"]), found <- found(json), do: found)}

      {:error, why} ->
        {:error, LinkedAsk.unread(name, why, "matches")}
    end
  end

  @doc "Sends the owner's tap to the machine of `row`. It is never sent twice."
  @spec act(map(), String.t()) :: :ok | {:error, String.t()}
  def act(%{instance: name, remote_id: id}, action) do
    case LinkedAsk.post(name, @path, %{"id" => id, "action" => action}) do
      {:ok, _done} -> :ok
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc "Sends `changes` (`Ontic.Events.update/4`) to the machine of `row`, and answers its filter now."
  @spec change(map(), map()) :: {:ok, Filter.t()} | {:error, String.t()}
  def change(%{instance: name, remote_id: id}, changes) do
    case LinkedAsk.post(name, @path, Map.merge(changes, %{id: id, action: "change"}), wait: :long) do
      {:ok, body} -> {:ok, filter(body["filter"])}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc "Whether Change can open for `row`. A linked machine may know a service that this one does not."
  @spec changes?(map()) :: boolean()
  def changes?(%{instance: _name, subscription: %{source: source}}),
    do: Events.service?(source.provider)

  def changes?(_here), do: true

  defp row(
         name,
         domains,
         %{"id" => "" <> _ = id, "subscription" => %{} = s, "source" => %{} = at} = json
       ) do
    source = struct_of(%Source{id: Remote.key(name, id)}, at, @source)

    if source.domain in domains do
      s = struct_of(%Subscription{}, s, @subscription)
      title = text(json["title"]) || "Unknown agent"

      [
        %{
          instance: name,
          remote_id: id,
          subscription: %{
            s
            | id: Remote.key(name, id),
              filter: filter(json["filter"]),
              source: source
          },
          heard: heard_of(json["heard"]),
          title: title,
          name: text(json["name"]) || title,
          by: by(name, json["agent"]),
          mark: Remote.mark_of(json["mark"]) || :unknown,
          path: if(slug = text(json["thread"]), do: Remote.thread_path(name, slug))
        }
      ]
    else
      []
    end
  end

  defp row(_name, _domains, _not_whole), do: []

  # A field that this Ontic does not know, or that is no list of texts, stays out.
  defp filter(%{} = filter) do
    for {field, values} <- filter,
        field in Filter.fields(),
        texts?(values),
        into: %{},
        do: {field, values}
  end

  defp filter(_none), do: %{}

  defp heard_of(%{} = heard) do
    %{
      last: struct_of(%Delivery{}, %{"due_at" => heard["last"]}, [:due_at]).due_at,
      since: if(is_integer(heard["since"]), do: heard["since"], else: 0),
      delivery: delivery(heard["delivery"])
    }
  end

  defp heard_of(_none), do: %{last: nil, since: 0, delivery: nil}

  defp delivery(%{} = json), do: struct_of(%Delivery{}, json, @delivery)
  defp delivery(_none), do: nil

  defp by(machine, %{"slug" => "" <> _ = slug, "name" => "" <> _ = name}),
    do: %{key: Remote.key(machine, slug), slug: slug, name: "#{name} (#{machine})"}

  defp by(_machine, _none), do: nil

  defp found(%{"id" => "" <> _ = id, "record" => %{} = record} = json) do
    case struct_of(%Record{}, record, @record) do
      %{at: %DateTime{}, kind: "" <> _} = record ->
        match = %Match{id: id, record: record, delivery: delivery(json["delivery"])}
        [%{match: match, turn: turn(json["turn"])}]

      _not_whole ->
        []
    end
  end

  defp found(_not_whole), do: []

  defp turn(%{"session_id" => "" <> _ = id, "seq" => seq}) when is_integer(seq),
    do: %{session_id: id, seq: seq}

  defp turn(_none), do: nil

  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil
end
