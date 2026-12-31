defmodule Ontic.Events.Jira do
  @moduledoc """
  New issues, moves, other changes and comments of Jira (ontic.events.jira), read through mcpd.

  A subscription names its places: a project by its key, a saved filter as `filter:10042`, or an
  issue. Only a key or a number goes into the search Ontic writes, so nobody types a query.

  A read asks each place for its issues, the last changed first, down to two minutes before the
  newest one of the last read. An issue that stands as it did costs nothing more. One that changed
  is read with its changes and its comments. Each request is a step of its own, so a pause that
  Jira asks for costs one step.

  An issue can be in more than one place, and one search can show a change before another does.
  So each saved filter is asked which of the changed issues it holds before anything is told, and
  the event names them all.

  The first read of a place only notes where it stands. All times are Jira's, but for two: a place
  that was quiet for an hour is read without the two minutes, since Ontic forgets keys after a
  week, and an empty one is looked up once an hour, because a search does not say that a project
  or a filter is gone. No text is kept in the cursor.
  """
  @behaviour Ontic.Events.Provider

  alias Ontic.Events.{Adf, Mcpd, Message}

  @service "jira"
  @changed "issue.changed"
  @issues 50
  @comments 50
  @changes 100
  # How late a search may show a change. Nobody has measured it.
  @overlap_seconds 120
  @settled_seconds 3_600
  @look_again_seconds 3_600
  @long 200
  @start "1970-01-01T00:00:00Z"
  @key "[A-Za-z][A-Za-z0-9_]{0,31}"
  @not_there ~w(not_found forbidden bad_request)

  # ontic.domains.req.jira_work_only
  @impl true
  def accounts(:work) do
    Mcpd.accounts(
      @service,
      {"project_get",
       "mcpd on this machine needs an update. Until then what you do in Jira yourself wakes no agent, and a project or filter that is gone looks quiet."}
    )
  end

  def accounts(:personal), do: []

  @impl true
  def missing, do: Mcpd.missing(@service)

  @impl true
  def here?, do: Mcpd.here?(@service)

  @impl true
  def fields, do: ~w(kinds resources subjects actors text_any)

  @impl true
  def kinds, do: ~w(issue.created issue.moved comment.created) ++ Map.keys(asked_kinds())

  # Labels, rank and sprint change all day on a busy project, so that wakes only who asked for it.
  @impl true
  def asked_kinds, do: %{@changed => "other changes, such as a new assignee"}

  @impl true
  def kind_words("issue.created"), do: "new issue"
  def kind_words("issue.moved"), do: "status changed"
  def kind_words(@changed), do: "issue changed"
  def kind_words("comment.created"), do: "new comment"
  def kind_words(_kind), do: nil

  @impl true
  def places_help,
    do:
      "Name at least one project by its key, a saved filter by its number or link, or an issue. Edited comments and deleted issues are not told."

  # mcpd has no list of projects, so these are the ones that changed lately.
  @impl true
  def resources(account) do
    params = %{
      "jql" => "updated >= -30d ORDER BY updated DESC",
      "fields" => ["project"],
      "max_results" => 100
    }

    case Mcpd.read(@service, account, "search", params) do
      {:ok, %{"items" => issues}} ->
        {:ok, for(%{"fields" => %{"project" => %{"key" => key}}} <- issues, uniq: true, do: key)}

      {:wait, _seconds, words} ->
        {:error, words}

      {:sign_in, words} ->
        {:error, words}

      {:error, _words} = error ->
        error
    end
  end

  @impl true
  def principal(account) do
    case Mcpd.principal(account) do
      {:ok, nil} -> {:error, "mcpd does not say who is signed in to Jira."}
      {:sign_in, words} -> {:error, words}
      answer -> answer
    end
  end

  ## What a subscription may name

  # An issue in subjects is a place too, and the machine with the login hears of places alone.
  # copy: agent
  @impl true
  def tidy(filter) do
    with {:ok, places} <- each(filter["resources"] || [], &place/1),
         {:ok, issues} <- each(filter["subjects"] || [], &issue/1) do
      filter = Map.drop(filter, ~w(resources subjects))

      case {places, issues} do
        {[], []} ->
          {:error, "#{example()} Name at least one."}

        {[], issues} ->
          {:ok, Map.put(filter, "resources", issues)}

        {places, []} ->
          {:ok, Map.put(filter, "resources", places)}

        {places, issues} ->
          {:ok, Map.merge(filter, %{"resources" => places, "subjects" => issues})}
      end
    end
  end

  defp each(texts, read) do
    names = Enum.map(texts, &(&1 |> String.trim() |> read.()))

    case Enum.find_index(names, &is_nil/1) do
      nil -> {:ok, names |> Enum.uniq() |> Enum.sort()}
      at -> {:error, "Ontic does not understand #{Enum.at(texts, at)}. #{example()}"}
    end
  end

  # copy: agent
  defp example,
    do:
      "Jira takes a project by its key, such as HARB, a saved filter by its number or link, such as filter:10042, or an issue, such as HARB-12."

  defp place(text), do: issue(text) || filter(text) || project(text)

  defp issue(text) do
    case Regex.run(
           ~r{\A(?:.*(?:/browse/|/issues/|selectedIssue=))?(#{@key}-[1-9]\d*)(?:[?&#/].*)?\z},
           text
         ) do
      [_all, key] -> String.upcase(key)
      nil -> nil
    end
  end

  defp filter(text) do
    case Regex.run(~r/\A(?:filter:|https:.*[?&]filter=)?([1-9]\d{0,17})(?:[&#].*)?\z/, text) do
      [_all, id] -> "filter:" <> id
      nil -> nil
    end
  end

  defp project(text) do
    case Regex.run(~r{\A(?:https:.*/(?:projects|browse)/)?(#{@key})(?:[?&#/].*)?\z}, text) do
      [_all, key] -> String.upcase(key)
      nil -> nil
    end
  end

  # copy: agent
  @impl true
  def check(account, filter, _by) do
    with {:ok, filter} <- tidy(filter) do
      Enum.reduce_while(filter["resources"], {:ok, filter}, fn name, found ->
        case there(account, name) do
          :yes -> {:cont, found}
          :no -> {:halt, {:error, gone([name])}}
          :unknown -> {:halt, {:error, unknown(name)}}
          {:wait, _seconds, words} -> {:halt, {:error, words}}
          {:sign_in, words} -> {:halt, {:error, words}}
          {:error, _words} = error -> {:halt, error}
        end
      end)
    end
  end

  # An older mcpd cannot look a place up. There an issue in it is the only sign.
  defp there(account, name) do
    {operation, params} = lookup(name)

    case Mcpd.ask(@service, account, operation, params) do
      {:ok, _page} -> :yes
      {:refused, "operation_not_allowed", _words} -> any_issue(account, name)
      {:refused, code, _words} when code in @not_there -> :no
      {:refused, _code, words} -> {:error, words}
      not_now -> not_now
    end
  end

  defp any_issue(account, name) do
    case Mcpd.ask(@service, account, "search", search(name, 1)) do
      {:ok, %{"items" => [_ | _]}} -> :yes
      {:ok, _empty} -> :unknown
      {:refused, code, _words} when code in @not_there -> :no
      {:refused, _code, words} -> {:error, words}
      not_now -> not_now
    end
  end

  defp lookup("filter:" <> id), do: {"filter_get", %{"filter" => id}}

  defp lookup(name) do
    if issue(name),
      do: {"issue_get", %{"issue" => name, "fields" => ["updated"]}},
      else: {"project_get", %{"project" => name}}
  end

  # copy: agent
  defp gone(names), do: "Jira shows no #{Enum.join(names, ", ")} to this login."

  # copy: agent
  defp unknown(name),
    do:
      "Jira shows no issue in #{name}. Whether it exists cannot be told until mcpd is updated on the machine with the login."

  ## Read

  @impl true
  def read(account, _wanted, %{"queue" => [_ | _]} = cursor), do: step(account, cursor)

  def read(account, wanted, cursor) do
    names = wanted |> Enum.flat_map(&(&1["resources"] || [])) |> Enum.uniq()

    with {:ok, me} <- me(account, cursor) do
      step(account, %{
        "me" => me,
        "said" => cursor["said"],
        "before" => cursor["places"] || %{},
        "places" => Map.new(names, &{&1, cursor["places"][&1] || %{}}),
        "done" => %{},
        "queue" => for(name <- names, do: %{"do" => "search", "place" => name})
      })
    end
  end

  # A place moves on as soon as it was searched, while the issues it showed still wait in the
  # queue. So a read that ended in the middle begins where its places stood before it.
  @impl true
  def restart(cursor),
    do:
      cursor
      |> Map.take(~w(me said))
      |> Map.put("places", cursor["before"] || cursor["places"] || %{})

  # Until mcpd names who is signed in, each read asks again.
  defp me(_account, %{"me" => "" <> _ = me}), do: {:ok, me}
  defp me(account, _cursor), do: Mcpd.principal(account)

  defp step(_account, %{"queue" => []} = cursor), do: {:ok, page([], cursor)}

  defp step(account, %{"queue" => [now | rest]} = cursor) do
    {operation, params} = request(now, cursor)

    case Mcpd.ask(@service, account, operation, params) do
      {:ok, answer} ->
        cursor = %{cursor | "queue" => rest, "me" => answer["principal_id"] || cursor["me"]}
        {events, cursor} = heard(now, answer, cursor)
        {:ok, page(events, cursor)}

      # One place or issue that is gone must not stop the others.
      {:refused, code, _words} when code in @not_there ->
        {:ok, page([], without(now, %{cursor | "queue" => rest}))}

      {:refused, "operation_not_allowed", _words} ->
        {:ok, page([], %{cursor | "queue" => rest})}

      {:refused, _code, words} ->
        {:error, words}

      not_now ->
        not_now
    end
  end

  defp request(%{"do" => "search", "place" => name} = now, _cursor) do
    params = search(name, @issues)
    {"search", if(now["next"], do: Map.put(params, "next_page_token", now["next"]), else: params)}
  end

  defp request(%{"do" => "member", "place" => name}, cursor) do
    ids = for %{"do" => "issue", "id" => id} <- cursor["queue"], do: id
    jql = "#{jql(name)} AND id in (#{Enum.join(ids, ", ")})"
    {"search", %{"jql" => jql, "fields" => ["updated"], "max_results" => 100}}
  end

  defp request(%{"do" => "look", "place" => name}, _cursor), do: lookup(name)

  defp request(%{"do" => "issue", "id" => id}, _cursor) do
    fields = ~w(summary description project creator created)
    {"issue_get", %{"issue" => id, "fields" => fields, "expand" => ["changelog"]}}
  end

  defp request(%{"do" => "changes", "id" => id, "next" => next}, _cursor),
    do: {"changelog_list", %{"issue" => id, "start_at" => next, "max_results" => @changes}}

  defp request(%{"do" => "comments", "id" => id, "next" => next}, _cursor) do
    params = %{"issue" => id, "order_by" => "-created", "max_results" => @comments}
    {"comments_list", Map.put(params, "start_at", next)}
  end

  defp search(name, most),
    do: %{
      "jql" => jql(name) <> " ORDER BY updated DESC",
      "fields" => ["updated"],
      "max_results" => most
    }

  defp jql("filter:" <> id), do: "filter = #{id}"
  defp jql(name), do: if(issue(name), do: ~s(issuekey = "#{name}"), else: ~s(project = "#{name}"))

  ## Which issues changed

  # An empty answer can mean that the place is gone.
  defp heard(%{"do" => "search", "place" => name} = now, %{"items" => []}, cursor)
       when not is_map_key(now, "next") do
    looked = time(cursor["places"][name]["looked"])
    old = DateTime.add(DateTime.utc_now(), -@look_again_seconds)

    if looked && DateTime.after?(looked, old),
      do: {[], cursor},
      else: {[], ahead(cursor, [%{"do" => "look", "place" => name}])}
  end

  defp heard(%{"do" => "search", "place" => name} = now, %{"items" => items} = answer, cursor) do
    place = Map.drop(cursor["places"][name], ~w(gone looked))
    issues = for %{"id" => id} = i <- items, at = time(i["fields"]["updated"]), do: {id, at}

    newest =
      time(now["newest"]) || latest([time(place["since"]) | Enum.map(issues, &elem(&1, 1))])

    if place["since"] do
      changed(cursor, now, place, issues, newest, answer["next_cursor"])
    else
      here = %{"from" => text(newest), "since" => text(newest), "seen" => %{}}
      {[], put_in(cursor, ["places", name], here)}
    end
  end

  defp heard(%{"do" => "member", "place" => name}, %{"items" => items}, cursor) do
    ids = Enum.map(items, & &1["id"])

    queue =
      for step <- cursor["queue"] do
        if step["do"] == "issue" and step["id"] in ids,
          do: Map.update!(step, "places", &[name | &1]),
          else: step
      end

    {[], %{cursor | "queue" => queue}}
  end

  # It is there and empty, so whatever comes is new.
  defp heard(%{"do" => "look", "place" => name}, _answer, cursor) do
    empty = %{"from" => @start, "since" => @start, "seen" => %{}}
    place = cursor["places"][name] |> Map.delete("gone") |> Map.put("looked", now())
    {[], put_in(cursor, ["places", name], Map.merge(empty, place))}
  end

  defp heard(%{"do" => "issue"} = now, %{"items" => [issue | _]}, cursor) do
    %{"id" => id, "key" => key, "fields" => %{"project" => project}} = issue
    log = issue["changelog"] || %{}
    changes = log["histories"] || []

    about = %{
      "id" => id,
      "key" => key,
      "resource" => project["key"],
      "places" => Enum.uniq([project["key"], key | now["places"]]),
      "url" => issue["url"] || address(project["self"], key),
      "floor" => now["floor"]
    }

    # What came with the issue can be cut. The list has the oldest first.
    cut? = (log["total"] || 0) > length(changes)
    last = max((log["total"] || 0) - @changes, 0)
    more = if cut?, do: [Map.merge(about, %{"do" => "changes", "next" => last})], else: []
    comments = Map.merge(about, %{"do" => "comments", "next" => 0})

    {created(issue, about, cursor["me"]) ++ changes(changes, about, cursor["me"]),
     ahead(cursor, more ++ [comments])}
  end

  defp heard(%{"do" => "changes"} = now, %{"items" => changes} = answer, cursor) do
    next = answer["next_cursor"]
    more = if next, do: [%{now | "next" => next}], else: []
    {changes(changes, now, cursor["me"]), ahead(cursor, more)}
  end

  defp heard(%{"do" => "comments"} = now, %{"items" => comments} = answer, cursor) do
    new = Enum.filter(comments, &new?(&1["created"], now))
    next = answer["next_cursor"]
    more = if next && length(new) == length(comments), do: [%{now | "next" => next}], else: []
    {Enum.map(new, &comment(&1, now, cursor["me"])), ahead(cursor, more)}
  end

  # Nothing there, or nothing Ontic understands.
  defp heard(_now, _answer, cursor), do: {[], cursor}

  defp ahead(cursor, steps), do: Map.update!(cursor, "queue", &(steps ++ &1))

  defp without(%{"do" => search, "place" => name}, cursor) when search in ~w(search look) do
    update_in(cursor, ["places", name], &Map.merge(&1, %{"gone" => true, "looked" => now()}))
  end

  defp without(_now, cursor), do: cursor

  # The issues of the last two minutes are kept with their time, so that one which did not change
  # since is not read again.
  defp changed(cursor, now, place, issues, newest, next) do
    name = now["place"]
    floor = new_from(place)
    new = for {_id, at} = issue <- issues, DateTime.after?(at, floor), do: issue
    keep = DateTime.add(newest, -@overlap_seconds)

    seen =
      for {id, at} <- new, DateTime.after?(at, keep), into: now["seen"] || %{}, do: {id, text(at)}

    known = fn {id, at} -> text(at) in [place["seen"][id], cursor["done"][id]] end
    changed = Enum.reject(new, known)

    steps =
      for {id, _at} <- changed,
          do: %{"do" => "issue", "id" => id, "floor" => text(floor), "places" => [name]}

    others = for {"filter:" <> _ = other, _place} <- cursor["places"], other != name, do: other

    members =
      if steps != [], do: for(o <- others, do: %{"do" => "member", "place" => o}), else: []

    {place, more} =
      if next && length(new) == length(issues) do
        rest = %{"do" => "search", "place" => name, "next" => next}
        {place, [Map.merge(rest, %{"newest" => text(newest), "seen" => seen})]}
      else
        {Map.merge(place, %{"since" => text(newest), "seen" => seen}), []}
      end

    done =
      if map_size(cursor["places"]) > 1, do: Map.new(changed, fn {id, at} -> {id, text(at)} end)

    cursor =
      cursor
      |> put_in(["places", name], place)
      |> Map.update!("done", &Map.merge(&1, done || %{}))
      |> ahead(members ++ steps ++ more)

    {[], cursor}
  end

  # What came after this is new. Nothing from before the first read of the place is.
  defp new_from(place) do
    since = time(place["since"])
    quiet? = DateTime.diff(DateTime.utc_now(), since) > @settled_seconds
    floor = DateTime.add(since, if(quiet?, do: 1, else: -@overlap_seconds))
    latest([floor, time(place["from"])])
  end

  defp page(events, %{"queue" => [_ | _]} = cursor),
    do: %{events: events, cursor: cursor, more?: true, trouble: cursor["said"]}

  defp page(events, cursor) do
    gone = for {name, %{"gone" => true}} <- cursor["places"], do: name
    said = if gone != [], do: gone(Enum.sort(gone))
    cursor = cursor |> Map.take(~w(me places)) |> Map.put("said", said)
    %{events: events, cursor: cursor, more?: false, trouble: said}
  end

  ## Events

  defp created(%{"fields" => fields} = issue, about, me) do
    if new?(fields["created"], about) do
      words = [fields["summary"], Adf.text(fields["description"])]
      words = words |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n\n")

      event =
        event(about, "created", "issue.created", fields["created"], fields["creator"], words)

      [Map.put(event, :echo?, ours?(issue, fields["creator"], me))]
    else
      []
    end
  end

  defp changes(changes, about, me) do
    for %{"id" => id, "created" => at} = change <- changes,
        new?(at, about) do
      items = change["items"] || []
      moved? = Enum.any?(items, &(&1["fieldId"] == "status" or &1["field"] == "status"))
      kind = if moved?, do: "issue.moved", else: @changed

      event =
        event(
          about,
          "change:#{id}",
          kind,
          at,
          change["author"],
          Enum.map_join(items, "\n", &words/1)
        )

      Map.merge(event, %{echo?: ours?(change, change["author"], me), asked_only?: not moved?})
    end
  end

  # Fewer people may read a restricted comment than read what the agent writes, so its text stays,
  # and the event says so.
  defp comment(%{"id" => id} = comment, about, me) do
    kept_back =
      cond do
        comment["jsdPublic"] == false -> :note
        comment["visibility"] != nil -> :comment
        true -> nil
      end

    words = if kept_back, do: Message.unread(kept_back), else: Adf.text(comment["body"])
    by = comment["author"]
    event = event(about, "comment:#{id}", "comment.created", comment["created"], by, words)
    url = event.url && "#{event.url}?focusedCommentId=#{id}"
    Map.merge(event, %{url: url, echo?: ours?(comment, by, me), withheld?: kept_back != nil})
  end

  defp event(about, what, kind, at, author, words) do
    %{
      key: "issue:#{about["id"]}:#{what}",
      at: time(at),
      kind: kind,
      resource: about["resource"],
      places: about["places"],
      subject: about["key"],
      actor: author["displayName"],
      outside?: author["accountType"] != "atlassian",
      text: words,
      url: about["url"]
    }
  end

  defp new?(at, about) do
    at = time(at)
    at != nil and DateTime.after?(at, time(about["floor"]))
  end

  # Agents write with the owner's login, and must not wake themselves. mcpd marks what it wrote.
  # Without the mark, as from an older mcpd, all of the own login counts as an agent's. While nobody
  # knows whose login it is only the mark counts, so that what other people write is told.
  defp ours?(%{"from_mcpd" => false}, _author, _me), do: false
  defp ours?(item, _author, nil), do: item["from_mcpd"] == true
  defp ours?(_item, author, me), do: author["accountId"] == me

  defp words(%{"field" => field} = item) do
    {first, rest} = String.split_at(field, 1)
    field = String.upcase(first) <> rest
    {from, to} = {item["fromString"], item["toString"]}

    if String.length(from || "") > @long or String.length(to || "") > @long or
         item["fieldId"] in ~w(description environment),
       do: "#{field} changed",
       else: "#{field}: #{named(from)} to #{named(to)}"
  end

  defp words(_item), do: ""

  defp named(value), do: if(value in [nil, ""], do: "none", else: value)

  # An older mcpd does not say the address of the site, but the project's own can.
  defp address("https://" <> _ = self, key) do
    case URI.parse(self).host do
      "api.atlassian.com" -> nil
      host -> "https://#{host}/browse/#{key}"
    end
  end

  defp address(_none, _key), do: nil

  ## Jira's times

  defp now, do: text(DateTime.utc_now())

  defp latest(times), do: times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime)

  defp time(nil), do: nil

  defp time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> %{at | microsecond: {elem(at.microsecond, 0), 6}}
      _no_time -> nil
    end
  end

  defp text(at), do: DateTime.to_iso8601(at)
end
