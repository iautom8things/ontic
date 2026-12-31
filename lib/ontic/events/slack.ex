defmodule Ontic.Events.Slack do
  @moduledoc """
  New messages and replies of Slack (ontic.events.slack), read through mcpd.

  Slack has no list of all news, so a subscription names its channels and each one is asked for
  its newest messages. Every message says when its last reply came, so only a thread with a new
  reply is read. A thread whose first message is older than those is still followed for 7 days
  after its last reply, 25 in each channel and five in a read, so its news can take five
  minutes. One that a subscription names is asked for in each read.

  A watch of all direct messages names no place. Slack does not say which conversation has news,
  so each read takes the ten that spoke last, within a day, and ten of the others in turns. With
  200 conversations news in a quiet one can take 20 minutes. Group messages count too. Old threads
  are not followed there. A conversation's first read tells what came since the first read of all.

  The cursor holds one time for each channel, the one of its newest message or reply, and
  Slack's own. A read looks two minutes further back, and Ontic knows by the key what it has. Once that
  time is an hour old it looks no further back, since Ontic forgets keys after a week.

  A page takes a step of the read: a page of a channel or a thread, or the authors on it that are
  not known yet. So a limit of Slack costs one step and never the whole read. No text is kept in
  the cursor.
  """
  @behaviour Ontic.Events.Provider

  alias Ontic.Events.Mcpd
  alias Ontic.Identity

  @service "slack"
  @messages 200
  @channels 999
  @overlap 120_000_000
  @settled 3_600_000_000
  @lookups 20
  @followed 25
  @asked 5
  @followed_for 7 * 86_400_000_000
  @direct Ontic.Events.Filter.direct()
  @lively 10
  @in_turn 10
  @lively_for 86_400_000_000
  @list_again 600_000_000
  @edited "message.edited"
  @told [nil, "bot_message", "file_share", "me_message", "thread_broadcast"]

  # Slack counts as work, as Jira does (ontic.domains.req.jira_work_only).
  @impl true
  def accounts(:work), do: Mcpd.accounts(@service)
  def accounts(:personal), do: []

  @impl true
  def here?, do: Mcpd.here?(@service)

  @impl true
  def missing, do: Mcpd.missing(@service)

  @impl true
  def fields, do: ~w(kinds resources subjects actors text_any)

  @impl true
  def kinds, do: ~w(message.created reply.created) ++ Map.keys(asked_kinds())

  # Many people correct what they just wrote, so that wakes only who asked for it.
  @impl true
  def asked_kinds, do: %{@edited => "edits"}

  @impl true
  def kind_words("message.created"), do: "new message"
  def kind_words("reply.created"), do: "reply in a thread"
  def kind_words(@edited), do: "edited message"
  def kind_words(_kind), do: nil

  @impl true
  def places_help,
    do:
      "Name at least one channel. A message you send with a file may not wake the agent. In a thread that began before the newest 200 messages, replies are heard for 7 days after its last one, in the 25 latest of a channel. Edits are heard for the newest 200 messages, not for replies."

  @impl true
  def principal(account) do
    case Mcpd.principal(account) do
      {:ok, nil} -> {:error, "mcpd does not say who is signed in to Slack."}
      answer -> waited(answer)
    end
  end

  # Channels and authors are looked up again, so nobody can put others in their place.
  @impl true
  def restart(cursor) do
    kept = Map.take(cursor, ~w(since threads edits))

    if direct = cursor["direct"],
      do: Map.put(kept, "direct", %{"from" => direct["from"], "listed" => ts(0), "all" => []}),
      else: kept
  end

  @impl true
  def resources(account), do: member_of(account, [], nil)

  # A page can be shorter than the limit and still not be the last one.
  defp member_of(account, found, next) do
    params = with_cursor(list(~w(public_channel private_channel)), next)

    with {:ok, %{"items" => channels} = page} <-
           waited(Mcpd.read(@service, account, "conversations_list", params)) do
      found = for(%{"is_member" => true, "name" => name} <- channels, do: name) ++ found

      if page["next_cursor"],
        do: member_of(account, found, page["next_cursor"]),
        else: {:ok, Enum.sort(found)}
    end
  end

  ## What a subscription may name

  # copy: agent
  @impl true
  def check(account, %{"resources" => [_ | _] = wanted} = filter, by) do
    wanted = wanted |> Enum.map(&place/1) |> Enum.uniq()

    cond do
      @direct not in wanted -> check(account, wanted, filter, by)
      by != :owner -> {:error, for_the_owner()}
      wanted == [@direct] -> tidy(%{filter | "resources" => wanted})
      true -> {:error, "All direct messages are a watch of their own. Name no channel with them."}
    end
  end

  def check(_account, _filter, _by),
    do: {:error, "Name the channels to listen to, such as release-ops."}

  # copy: agent
  defp check(account, wanted, filter, by) do
    with {:ok, filter} <- tidy(filter),
         {:ok, places} <- waited(places(account, wanted)) do
      missing = Enum.reject(wanted, &places[&1])

      cond do
        missing != [] ->
          {:error, gone(missing)}

        by != :owner and Enum.any?(places, fn {_name, place} -> place["direct"] end) ->
          {:error, for_the_owner()}

        true ->
          {:ok, Map.put(filter, "resources", for({_name, place} <- places, do: place["name"]))}
      end
    end
  end

  # copy: agent
  defp for_the_owner,
    do:
      "An agent cannot subscribe to direct messages. #{Identity.display_name()} can do it for you on the Watches page."

  # Slack names a group message by its people, after mpdm-, and one with a person by its id.
  @impl true
  def direct?(filter),
    do:
      Enum.any?(
        filter["resources"] || [],
        &(&1 == @direct or &1 =~ ~r/\A(mpdm-|D[A-Z0-9]{6,}\z)/)
      )

  @impl true
  def tidy(filter) do
    with :ok <- threads(filter["subjects"] || []) do
      people = for name <- filter["actors"] || [], do: name |> bare("@") |> String.downcase()
      {:ok, if(people == [], do: filter, else: Map.put(filter, "actors", people))}
    end
  end

  # A name, or the id of a link that Slack copies. Only a direct message has no name.
  defp place(text) do
    case Regex.run(~r{/archives/([A-Z0-9]+)}, text) do
      [_link, id] -> id
      nil -> if id?(text), do: text, else: text |> bare("#") |> String.downcase()
    end
  end

  defp id?(text), do: text =~ ~r/\A[CDG][A-Z0-9]{6,}\z/
  defp bare(text, sign), do: text |> String.trim() |> String.trim_leading(sign)

  # copy: agent
  defp threads(subjects) do
    if Enum.all?(subjects, &(&1 =~ ~r/\A\d{10}\.\d{6}\z/)),
      do: :ok,
      else:
        {:error,
         "A thread in subjects is named by the ts of its first message, such as 1735556400.000100."}
  end

  # copy: agent
  defp gone(names), do: "Slack shows no channel #{Enum.join(names, ", ")} to this login."

  # Each of `wanted` with its channel, nil for one that Slack does not show.
  defp places(account, wanted) do
    {direct, named} = Enum.split_with(wanted, &(id?(&1) and String.starts_with?(&1, "D")))
    found = Map.new(direct, &{&1, %{"id" => &1, "name" => &1, "direct" => true}})
    places(account, named, found, nil)
  end

  defp places(_account, [], found, _next), do: {:ok, found}

  defp places(account, wanted, found, next) do
    params = with_cursor(list(~w(public_channel private_channel mpim)), next)

    with {:ok, %{"items" => channels} = page} <-
           Mcpd.read(@service, account, "conversations_list", params) do
      here =
        for channel <- channels,
            name <- [channel["name"], channel["id"]],
            name in wanted,
            into: %{} do
          {name,
           %{
             "id" => channel["id"],
             "name" => channel["name"],
             "direct" => channel["is_mpim"] == true
           }}
        end

      found = Map.merge(found, here)
      left = wanted -- Map.keys(here)

      if page["next_cursor"],
        do: places(account, left, found, page["next_cursor"]),
        else: {:ok, Map.merge(Map.new(left, &{&1, nil}), found)}
    end
  end

  defp waited({:wait, _seconds, words}), do: {:error, words}
  defp waited({:sign_in, words}), do: {:error, words}
  defp waited(answer), do: answer

  defp list(types), do: %{"types" => types, "exclude_archived" => true, "limit" => @channels}

  ## Read

  @impl true
  def read(account, _wanted, %{"queue" => [_ | _]} = cursor), do: step(account, cursor)

  def read(account, wanted, cursor) do
    names = wanted |> Enum.flat_map(&(&1["resources"] || [])) |> Enum.uniq()
    all? = @direct in names
    names = names -- [@direct]
    known = Map.take(cursor["places"] || %{}, names)

    with {:ok, me} <- me(account, cursor),
         {:ok, new} <- places(account, names -- Map.keys(known)),
         {:ok, direct} <- direct(account, all?, cursor["direct"]) do
      places = Map.merge(known, new)
      here = for {name, %{"id" => id} = place} <- places, do: {id, name, all? and place["direct"]}
      {turn, direct} = turn(direct, cursor["since"] || %{}, Enum.map(here, &elem(&1, 0)))
      missing = for {name, nil} <- places, do: name

      step(account, %{
        "me" => me,
        "places" => places,
        "people" => cursor["people"] || %{},
        "day" => cursor["day"],
        "since" => cursor["since"] || %{},
        "newest" => %{},
        "threads" => cursor["threads"] || %{},
        "edits" => cursor["edits"] || %{},
        "edited" => Enum.any?(wanted, &(@edited in (&1["kinds"] || []))),
        "direct" => direct,
        "queue" =>
          for(
            {id, name, all?} <- here,
            do: id |> channel(name, wanted) |> Map.put("direct", all?)
          ) ++
            turn,
        "said" => cursor["said"],
        "gone" => missing
      })
    end
  end

  # Every conversation, those that nobody read yet first. A list that is ten minutes old is read
  # again, so that the first word of a new person comes soon.
  defp direct(_account, false, _known), do: {:ok, nil}

  defp direct(account, true, known) do
    now = System.os_time(:microsecond)
    known = known || %{"from" => ts(now), "listed" => ts(0), "all" => []}

    if now - us(known["listed"]) < @list_again do
      {:ok, known}
    else
      with {:ok, found} <- conversations(account, [], nil) do
        ids = Enum.map(found, &hd/1)
        old = for [id, _name] = one <- known["all"], id in ids, do: one
        {:ok, %{known | "listed" => ts(now), "all" => (found -- old) ++ old}}
      end
    end
  end

  defp conversations(account, found, next) do
    params = with_cursor(list(~w(im mpim)), next)

    with {:ok, %{"items" => items} = page} <-
           Mcpd.read(@service, account, "conversations_list", params) do
      found = found ++ for %{"id" => id} = item <- items, do: [id, item["name"] || id]

      if page["next_cursor"],
        do: conversations(account, found, page["next_cursor"]),
        else: {:ok, found}
    end
  end

  @impl true
  def forget_direct(cursor) do
    named = for {_name, %{"id" => id}} <- cursor["places"] || %{}, do: id

    cursor
    |> Map.delete("direct")
    |> Map.update("since", %{}, &Map.take(&1, named))
    |> Map.update("edits", %{}, &Map.take(&1, named))
    |> Map.update("queue", [], fn queue -> Enum.reject(queue, & &1["from"]) end)
  end

  # Whose turn it is in this read. Those that a subscription names are read anyway.
  defp turn(nil, _since, _named), do: {[], nil}

  defp turn(%{"all" => all, "from" => from} = direct, since, named) do
    lately = System.os_time(:microsecond) - @lively_for
    all = Enum.reject(all, fn [id, _name] -> id in named end)

    lively =
      all
      |> Enum.filter(fn [id, _name] -> us(since[id]) > lately end)
      |> Enum.sort_by(fn [id, _name] -> us(since[id]) end, :desc)
      |> Enum.take(@lively)

    quiet = Enum.take(all -- lively, @in_turn)

    queue =
      for [id, name] <- lively ++ quiet,
          do: %{"in" => id, "name" => name, "direct" => true, "from" => from}

    {queue, %{direct | "all" => (all -- quiet) ++ quiet}}
  end

  defp me(_account, %{"me" => me}), do: {:ok, me}
  defp me(account, _cursor), do: Mcpd.principal(account)

  defp channel(id, name, wanted) do
    threads =
      for %{"resources" => names, "subjects" => threads} <- wanted, name in names, do: threads

    %{"in" => id, "name" => name, "threads" => threads |> Enum.concat() |> Enum.uniq()}
  end

  defp step(_account, %{"queue" => []} = cursor), do: {:ok, page([], cursor)}

  defp step(account, %{"queue" => [now | rest]} = cursor) do
    case messages(account, now, floor(cursor, now)) do
      {:ok, page} ->
        heard(account, cursor, now, page)

      # A thread can go with its first message. A channel that is gone must not stop the others.
      {:refused, code, _words} when code in ~w(not_found forbidden bad_request) ->
        gone = if now["thread"] || now["from"], do: [], else: [now["name"]]
        cursor = forget(cursor, now["in"], [now["thread"]])
        {:ok, page([], %{cursor | "queue" => rest, "gone" => cursor["gone"] ++ gone})}

      {:refused, _code, words} ->
        {:error, words}

      other ->
        other
    end
  end

  defp messages(account, %{"in" => id, "thread" => thread} = now, floor) do
    params = %{"channel" => id, "ts" => thread, "oldest" => ts(floor), "limit" => @messages}
    Mcpd.ask(@service, account, "conversations_replies", with_cursor(params, now["next"]))
  end

  defp messages(account, %{"in" => id} = now, _floor) do
    params = %{"channel" => id, "limit" => @messages}
    Mcpd.ask(@service, account, "conversations_history", with_cursor(params, now["next"]))
  end

  defp with_cursor(params, nil), do: params
  defp with_cursor(params, next), do: Map.put(params, "cursor", next)

  defp heard(account, cursor, now, %{"items" => messages} = page) do
    cursor = newest(cursor, now, messages)
    floor = floor(cursor, now)
    new = Enum.filter(messages, &(us(&1["ts"]) > floor))
    told = Enum.filter(new, &(&1["subtype"] in @told))
    edited = edited(cursor, now, messages)
    {own, others} = Enum.split_with(told ++ edited, &own_post?(&1, cursor["me"]))
    authors = for %{"user" => user} when is_binary(user) <- others, uniq: true, do: user

    case authors -- Map.keys(cursor["people"]) do
      [] ->
        people = cursor["people"]
        echoes = for post <- own, do: post |> event(account, now, people) |> Map.put(:echo?, true)
        events = echoes ++ Enum.map(others, &event(&1, account, now, people))
        {older, cursor} = cursor |> note_edits(now, messages) |> follow(now, messages)
        next = next(now, page, length(new) == length(messages))
        more = threads(now, messages, floor) ++ older ++ next
        {:ok, page(events, %{cursor | "queue" => more ++ tl(cursor["queue"])})}

      strangers ->
        learn(account, cursor, strangers)
    end
  end

  # The messages on the newest page of a channel that an earlier read had and that were edited
  # since. One that is new as well is told as it reads now.
  defp edited(%{"edited" => true} = cursor, %{"in" => id} = now, messages) do
    known = cursor["edits"][id]
    since = us(cursor["since"][id])

    if known && newest_page?(now) do
      for %{"edited" => %{"ts" => <<_, _::binary>> = at}} = message <- messages,
          us(at) > us(known) and us(message["ts"]) <= since and message["subtype"] in @told,
          do: Map.put(message, "edited_at", at)
    else
      []
    end
  end

  defp edited(_cursor, _now, _messages), do: []

  # Slack's own times alone: the last edit or message on the page is what the next read has seen.
  defp note_edits(cursor, %{"in" => id} = now, messages) do
    if newest_page?(now) do
      edits = cursor["edits"] || %{}
      times = Enum.flat_map(messages, &[us(&1["ts"]), us(&1["edited"]["ts"])])
      Map.put(cursor, "edits", Map.put(edits, id, ts(Enum.max([us(edits[id]) | times]))))
    else
      cursor
    end
  end

  defp newest_page?(now), do: now["thread"] == nil and now["next"] == nil

  # Agents post with the owner's login, and must not wake themselves. Slack's apps mark what a
  # person typed there. Without that mark, or from an older mcpd, it counts as an agent's.
  defp own_post?(%{"user" => me} = message, me) when is_binary(me),
    do: message["has_client_msg_id"] != true or message["bot_id"] != nil

  defp own_post?(_message, _me), do: false

  # The first page of a channel says what its newest message or reply is.
  defp newest(cursor, %{"in" => id}, messages) do
    if cursor["newest"][id] do
      cursor
    else
      times = Enum.flat_map(messages, &[us(&1["ts"]), us(&1["latest_reply"])])
      put_in(cursor, ["newest", id], ts(Enum.max([us(cursor["since"][id]) | times])))
    end
  end

  # What came after this is new. The first read of a channel tells what it finds to nobody, but
  # Ontic keeps its keys, so the next read knows it again.
  defp floor(_cursor, %{"after" => last}), do: overlap(us(last))

  defp floor(%{"since" => since}, %{"in" => id, "from" => from}) when not is_map_key(since, id),
    do: us(from)

  defp floor(%{"since" => since, "newest" => newest}, %{"in" => id}) do
    if is_map_key(since, id),
      do: overlap(us(since[id])),
      else: max(us(newest[id]) - @overlap, 0)
  end

  defp overlap(time),
    do: if(System.os_time(:microsecond) - time > @settled, do: time, else: time - @overlap)

  defp threads(%{"thread" => _thread}, _messages, _floor), do: []

  defp threads(now, messages, floor) do
    news = for message <- messages, us(message["latest_reply"]) > floor, do: message["ts"]
    named = (now["threads"] || []) -- Enum.map(messages, & &1["ts"])
    for ts <- news ++ named, do: now |> Map.take(~w(in name direct from)) |> Map.put("thread", ts)
  end

  # The threads of a channel that had a reply lately, each with the time of its last one, those
  # first that were not asked for the longest. Slack says the news of those on the page itself.
  defp follow(cursor, %{"from" => _in_turn}, _messages), do: {[], cursor}

  defp follow(cursor, %{"thread" => thread, "in" => id}, messages) do
    last = messages |> Enum.map(&us(&1["ts"])) |> Enum.max(fn -> 0 end)

    known =
      Enum.find_value(followed(cursor, id), 0, fn [ts, last] -> if ts == thread, do: us(last) end)

    {[], remember(cursor, id, [[thread, ts(max(last, known))]])}
  end

  defp follow(cursor, %{"next" => _older_page}, _messages), do: {[], cursor}

  defp follow(cursor, %{"in" => id} = now, messages) do
    cursor = forget(cursor, id, Enum.map(messages, & &1["ts"]) ++ (now["threads"] || []))
    asked = cursor |> followed(id) |> Enum.take(@asked)

    here =
      for %{"ts" => ts, "latest_reply" => <<_, _::binary>> = last} <- messages, do: [ts, last]

    {for(
       [ts, last] <- asked,
       do: %{"in" => id, "name" => now["name"], "thread" => ts, "after" => last}
     ), remember(cursor, id, asked ++ here)}
  end

  defp followed(cursor, id), do: cursor["threads"][id] || []

  defp forget(cursor, id, threads) do
    left = Enum.reject(followed(cursor, id), fn [ts, _last] -> ts in threads end)
    put_in(cursor, ["threads", id], left)
  end

  defp remember(cursor, id, threads) do
    cursor = forget(cursor, id, Enum.map(threads, &hd/1))
    from = us(cursor["newest"][id]) - @followed_for
    all = for [_ts, last] = thread <- followed(cursor, id) ++ threads, us(last) > from, do: thread
    keep = all |> Enum.sort_by(fn [_ts, last] -> us(last) end, :desc) |> Enum.take(@followed)
    put_in(cursor, ["threads", id], Enum.filter(all, &(&1 in keep)))
  end

  # A thread is asked for what is new alone. A channel goes back until it meets what is known.
  defp next(now, %{"next_cursor" => next}, all_new?) when is_binary(next) do
    if now["thread"] || all_new?,
      do: [now |> Map.put("next", next) |> Map.delete("threads")],
      else: []
  end

  defp next(_now, _page, _all_new?), do: []

  # The page is asked for again with its authors known, so that no text waits in the cursor.
  defp learn(account, cursor, strangers) do
    strangers
    |> Enum.take(@lookups)
    |> Enum.reduce_while({:ok, %{}}, fn user, {:ok, people} ->
      case Mcpd.ask(@service, account, "user_info", %{"user" => user}) do
        {:ok, %{"items" => [person | _]}} ->
          {:cont, {:ok, Map.put(people, user, person(person, account))}}

        {:refused, code, _words} when code in ~w(not_found forbidden bad_request) ->
          {:cont, {:ok, Map.put(people, user, %{"name" => nil, "outside" => true})}}

        _not_now when people != %{} ->
          {:halt, {:ok, people}}

        {:refused, _code, words} ->
          {:halt, {:error, words}}

        {:ok, _no_person} ->
          {:cont, {:ok, Map.put(people, user, %{"name" => nil, "outside" => true})}}

        not_now ->
          {:halt, not_now}
      end
    end)
    |> case do
      {:ok, people} -> {:ok, page([], Map.update!(cursor, "people", &Map.merge(&1, people)))}
      not_now -> not_now
    end
  end

  # A bot passes on what others wrote, and a guest is of another organization.
  defp person(person, account) do
    member? = person["team_id"] == account.workspace
    marks = ~w(is_bot is_restricted is_ultra_restricted is_stranger)

    %{
      "name" => person["name"],
      "outside" => not member? or Enum.any?(marks, &(person[&1] == true))
    }
  end

  defp page(events, %{"queue" => [_ | _]} = cursor),
    do: %{events: events, cursor: cursor, more?: true, trouble: cursor["said"]}

  defp page(events, cursor) do
    said = if cursor["gone"] != [], do: gone(Enum.sort(cursor["gone"]))
    ids = for {_name, %{"id" => id}} <- cursor["places"], do: id
    direct = for [id, _name] <- cursor["direct"]["all"] || [], do: id
    since = Map.merge(cursor["since"], cursor["newest"])
    today = Date.to_iso8601(Date.utc_today())

    %{
      events: events,
      more?: false,
      trouble: said,
      cursor: %{
        "me" => cursor["me"],
        "places" => cursor["places"],
        # A member can become a guest, so each author is looked up again on another day.
        "people" => if(cursor["day"] == today, do: cursor["people"], else: %{}),
        "day" => today,
        "since" => Map.take(since, ids ++ direct),
        "direct" => cursor["direct"],
        "threads" => Map.take(cursor["threads"], ids),
        "edits" => Map.take(cursor["edits"] || %{}, ids ++ direct),
        "said" => said
      }
    }
  end

  ## Events

  defp event(%{"edited_at" => at} = message, account, now, people) do
    message
    |> Map.delete("edited_at")
    |> event(account, now, people)
    |> Map.merge(%{
      key: "message:#{now["in"]}:#{message["ts"]}:edited:#{at}",
      at: DateTime.from_unix!(us(at), :microsecond),
      kind: @edited,
      asked_only?: true
    })
  end

  defp event(message, account, now, people) do
    %{"ts" => ts} = message
    thread = message["thread_ts"] || ts
    author = people[message["user"]] || %{"name" => nil, "outside" => true}

    %{
      key: "message:#{now["in"]}:#{ts}",
      at: DateTime.from_unix!(us(ts), :microsecond),
      kind: if(thread == ts, do: "message.created", else: "reply.created"),
      resource: now["name"],
      subject: thread,
      actor: author["name"],
      outside?: author["outside"] or message["bot_id"] != nil,
      direct?: now["direct"] == true,
      text: words(message["text"] || "", people),
      url:
        "https://app.slack.com/client/#{account.workspace}/#{now["in"]}/thread/#{now["in"]}-#{thread}"
    }
  end

  # Slack's marks for people, channels and links, as a person reads them.
  defp words(text, people) do
    ~r/<([^<>]+)>/
    |> Regex.replace(text, fn _all, mark ->
      mark |> String.split("|", parts: 2) |> mark(people)
    end)
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  defp mark(["@" <> user | _label], people), do: "@" <> (people[user]["name"] || "someone")
  defp mark(["#" <> _id, label], _people), do: "#" <> label
  defp mark(["#" <> id], _people), do: "#" <> id
  defp mark(["!" <> _command, label], _people), do: label
  defp mark(["!" <> command], _people), do: "@" <> command
  defp mark([url, label], _people), do: "#{label} (#{url})"
  defp mark([url], _people), do: url

  ## Slack's times, in microseconds

  defp us(nil), do: 0

  defp us(ts) do
    [seconds | rest] = String.split(ts, ".", parts: 2)
    part = rest |> Enum.join() |> String.pad_trailing(6, "0")
    String.to_integer(seconds) * 1_000_000 + String.to_integer(part)
  end

  defp ts(us) do
    part = us |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
    "#{div(us, 1_000_000)}.#{part}"
  end
end
