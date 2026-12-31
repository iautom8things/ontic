defmodule Ontic.Events.Sentry.Places do
  @moduledoc """
  The states of a watched Sentry project (ontic.events.sentry_states). A place is a project's
  number and one environment, such as `41/production`. An issue in it is
  `41/production/5512345678`.

    * `issue.state`: how an issue stands that had an event since the last read.
    * `place.state`: the newest issues, the last event and the releases. It comes at the first
      read for a watch, every 10 minutes and with each new issue.
    * `issue.proof`: the events of one issue for each release, at most every 5 minutes while they
      move, else once an hour.

  The other machine names a place, never a query. An issue of another project is dropped, and the
  releases of an issue are asked for only once its project is known. Titles, messages, culprits
  and people are never among the facts. Whoever has a site's public key can choose a release, a
  type or a file, so each has to fit a pattern here too, and stays a stranger's word.

  Its cursor holds each place and each followed issue. A place is read by the time of the last
  event, down to two minutes before the newest one of the last read, 5 pages in one read. What is
  left goes on in the next.
  """
  require Logger

  alias Ontic.Events.Mcpd
  alias Ontic.Instances

  @service "sentry"
  @proof "issue.proof"
  @place_kinds ~w(issue.state place.state)
  @limit 100
  @title_pages 3
  @pages 5
  @overlap_seconds 120
  @place_seconds 600
  @moved_seconds 300
  @still_seconds 3_600
  @proofs 10
  @releases 30
  @kept_days 90
  # A state is at most 6 KiB with its envelope.
  @facts_bytes 5_500

  @place ~r/\A(\d{1,19})\/([^\x00-\x1f\/]{1,64})\z/u
  @named ~r/\A([a-z0-9_-]{1,100})\/([^\x00-\x1f\/]{1,64})\z/u
  @issue ~r/\A(\d{1,19})\/([^\x00-\x1f\/]{1,64})\/(\d{1,19})\z/u
  @short ~r/\A[A-Z0-9_-]{1,64}\z/
  @release ~r/\A[A-Za-z0-9@._+\/-]{1,200}\z/
  @type_name ~r/\A(?=.{1,64}\z)[A-Z][A-Za-z0-9]*([.:]{1,2}[A-Z][A-Za-z0-9]*){0,5}\z/
  @file_name ~r/\A[A-Za-z0-9_.\/-]{1,200}\z/
  @word ~r/\A[a-z_]{1,30}\z/

  @doc "The kinds that are states."
  @spec kinds() :: [String.t()]
  def kinds, do: [@proof | @place_kinds]

  @doc "Whether a filter of `wanted` is for states."
  @spec wanted?([map()]) :: boolean()
  def wanted?(wanted), do: Enum.any?(wanted, &is_map_key(&1, "readers"))

  ## What a watch may name

  @doc """
  The filter with its project as a number. A name is looked up among Sentry's projects. An issue
  has to be one of that project, and the answer says its short id.
  """
  @spec check(map(), map()) :: {:ok, map()} | {:ok, map(), map()} | {:error, String.t()}
  def check(account, %{"kinds" => [@proof], "resources" => [resource]} = filter) do
    case Regex.run(@issue, resource) do
      [_all, project, _environment, id] ->
        with {:ok, issue} <- issue_of(account, project, id),
             do: {:ok, filter, %{"short_id" => fits(issue["shortId"], @short)}}

      nil ->
        {:error, "Name an issue as project/environment/issue, in Sentry's numbers."}
    end
  end

  def check(account, %{"kinds" => kinds, "resources" => [resource]} = filter) do
    cond do
      @proof in kinds ->
        {:error, "An issue and a project are watched one by one."}

      resource =~ @place ->
        {:ok, filter}

      match = Regex.run(@named, resource) ->
        [_all, slug, environment] = match

        with {:ok, id} <- project_named(account, slug, environment, nil),
             do: {:ok, %{filter | "resources" => ["#{id}/#{environment}"]}}

      true ->
        {:error, "Name a project and one environment, such as checkout-api/production."}
    end
  end

  @doc """
  The titles of the issues of `project` in `environment`, by their ids, those with the newest
  events first. Only the owner's page asks (`Ontic.Sentry.Titles`), and nobody keeps them.
  """
  @spec titles(map(), String.t(), String.t()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, String.t()}
  def titles(account, project, environment),
    do: titles(account, {nil, project, environment}, nil, @title_pages, [])

  defp titles(_account, _place, _next, 0, all), do: {:ok, all}

  defp titles(account, place, next, pages, all) do
    query = %{"query" => "", "sort" => "date"}

    with {:ok, %{"items" => issues} = page} <- issues(account, place, query, next) do
      found =
        for %{"id" => id, "title" => "" <> title} = issue <- issues,
            in_project?(issue, elem(place, 1)),
            do: {id, title}

      if page["next_cursor"],
        do: titles(account, place, page["next_cursor"], pages - 1, all ++ found),
        else: {:ok, all ++ found}
    else
      failed -> failed(failed)
    end
  end

  @doc "Whose login `account` is. An mcpd from before these reads cannot answer."
  @spec principal(map()) :: {:ok, String.t()} | {:error, String.t()}
  def principal(account) do
    case ask(account, "projects_list", %{}) do
      {:ok, %{"principal_id" => "" <> _ = id}} -> {:ok, id}
      {:ok, _page} -> {:error, outdated()}
      failed -> failed(failed)
    end
  end

  defp project_named(account, slug, environment, next) do
    with {:ok, %{"items" => projects} = page} <-
           ask(account, "projects_list", with_cursor(%{}, next)) do
      case {Enum.find(projects, &(&1["slug"] == slug)), page["next_cursor"]} do
        {nil, nil} ->
          {:error, "Sentry shows no project #{slug} to this login."}

        {nil, next} ->
          project_named(account, slug, environment, next)

        {%{"environments" => [_ | _] = all, "id" => id}, _next} ->
          if environment in all,
            do: {:ok, id},
            else: {:error, "The project #{slug} has no environment #{environment}."}

        {%{"id" => id}, _next} ->
          {:ok, id}
      end
    else
      failed -> failed(failed)
    end
  end

  defp issue_of(account, project, id) do
    case ask(account, "issue_get", %{"issue" => id}) do
      {:ok, %{"items" => [%{"id" => ^id, "project" => %{"id" => ^project}} = issue]}} ->
        {:ok, issue}

      {:ok, _other} ->
        {:error, "That issue is not in this project."}

      failed ->
        failed(failed)
    end
  end

  defp failed({:wait, _seconds, words}), do: {:error, words}
  defp failed({:error, _words} = error), do: error

  ## Reading

  @doc """
  One step for the filters of `wanted` that are for states. `cursor` is its own, nil at first.
  What cannot be read is named in `trouble`, and the rest goes on. The cursor keeps it, so that it
  stands until a whole read came without it.
  """
  @spec read(map(), [map()], map() | nil) ::
          {:ok, %{states: [map()], cursor: map(), more?: boolean(), trouble: String.t() | nil}}
          | {:wait, pos_integer(), String.t()}
  def read(account, wanted, cursor) do
    cursor = begun(cursor || %{}, wanted)

    case cursor["todo"] do
      [] ->
        done(cursor, [])

      [resource | rest] ->
        readers = readers(wanted)[resource] || []

        case step(account, resource, readers, cursor) do
          {:ok, states, cursor, :again} ->
            done(cursor, states)

          {:ok, states, cursor, :next} ->
            done(%{cursor | "todo" => rest}, states)

          {:error, words} ->
            done(Map.merge(cursor, %{"todo" => rest, "trouble" => words}), [])

          {:wait, _seconds, _words} = wait ->
            wait
        end
    end
  end

  @doc "The cursor as another login goes on from it: down to the last finished read, once more."
  @spec restart(map()) :: map()
  def restart(cursor) do
    places =
      Map.new(cursor["places"] || %{}, fn {place, had} ->
        {place, Map.drop(had, ~w(next top telling))}
      end)

    cursor |> Map.take(~w(proofs trouble)) |> Map.put("places", places)
  end

  # The places first, since they show which issues moved.
  defp begun(%{"todo" => _} = cursor, _wanted), do: cursor

  defp begun(cursor, wanted) do
    {issues, places} = wanted |> readers() |> Map.keys() |> Enum.split_with(&(&1 =~ @issue))

    places_now =
      for place <- places,
          into: %{},
          do: {place, cursor["places"][place] || %{"since" => text(DateTime.utc_now())}}

    %{
      "places" => Map.new(places_now, fn {place, had} -> {place, Map.put(had, "pages", 0)} end),
      "proofs" => Map.new(issues, &{&1, cursor["proofs"][&1] || %{}}),
      "todo" => Enum.sort(places),
      "before" => cursor["trouble"],
      "left" => for({id, readers} <- readers(wanted), id in issues, into: %{}, do: {id, readers})
    }
  end

  defp readers(wanted) do
    for %{"readers" => readers, "resources" => [resource]} <- wanted, reduce: %{} do
      all -> Map.update(all, resource, readers, &Enum.uniq(readers ++ &1))
    end
  end

  # Once the places are read it is known which issues are due.
  defp done(%{"todo" => [], "left" => left} = cursor, states) do
    cursor |> Map.delete("left") |> Map.put("todo", due(cursor["proofs"], left)) |> done(states)
  end

  defp done(cursor, states) do
    more? = cursor["todo"] != [] or is_map_key(cursor, "left")
    kept = if more?, do: cursor, else: Map.take(cursor, ~w(places proofs trouble))
    trouble = cursor["trouble"] || if(more?, do: cursor["before"])
    {:ok, %{states: states, cursor: kept, more?: more?, trouble: trouble}}
  end

  defp due(proofs, left) do
    due =
      for {resource, readers} <- left, proof = proofs[resource], due?(proof, readers) do
        {proof["at"] || "", resource}
      end

    due |> Enum.sort() |> Enum.take(@proofs) |> Enum.map(&elem(&1, 1))
  end

  defp due?(proof, readers) do
    readers -- (proof["readers"] || []) != [] or
      older?(proof["at"], if(proof["moved"], do: @moved_seconds, else: @still_seconds))
  end

  defp older?(at, seconds) do
    at = time(at)
    at == nil or DateTime.diff(DateTime.utc_now(), at) >= seconds
  end

  defp step(account, resource, readers, cursor) do
    case Regex.run(@issue, resource) do
      [_all, project, environment, id] ->
        proof(account, {resource, project, environment, id}, readers, cursor)

      nil ->
        [_all, project, environment] = Regex.run(@place, resource)
        place(account, {resource, project, environment}, readers, cursor)
    end
  end

  ## A place

  defp place(account, {resource, project, _environment} = place, readers, cursor) do
    had = cursor["places"][resource]
    query = %{"query" => "", "sort" => "date"}

    with {:ok, %{"items" => items} = page} <- issues(account, place, query, had["next"]) do
      seen = for issue <- items, at = time(issue["lastSeen"]), do: {issue, at}
      last_seen = latest([time(had["last_seen"]) | Enum.map(seen, &elem(&1, 1))])
      top = latest([time(had["top"]) | Enum.map(seen, &elem(&1, 1))])
      down_to = down_to(had, top)

      new =
        for {issue, at} <- seen,
            down_to == nil or not DateTime.before?(at, down_to),
            do: {issue, at}

      facts = for {issue, _at} <- new, facts = facts(issue, project, account), do: facts

      left_out = items |> told_of(new) |> Enum.count(&blind?(&1, project))

      if left_out > 0,
        do: Logger.warning("Left out #{left_out} Sentry issues without a time or number to read.")

      # An issue of the last two minutes is read again, and told only when it changed.
      told = had["told"] || %{}
      states = for one <- facts, told[one["id"]] != mark(one), do: state(resource, one)
      kept = for {issue, at} <- new, not DateTime.before?(at, overlap(top)), do: issue["id"]
      now_told = for one <- facts, one["id"] in kept, into: %{}, do: {one["id"], mark(one)}

      over? = page["next_cursor"] == nil or length(new) < length(seen)

      now =
        had
        |> Map.put("last_seen", text(last_seen))
        |> Map.put("telling", Map.merge(had["telling"] || %{}, now_told))
        |> Map.put(
          "blind",
          had["blind"] == true or left_out > 0
        )
        |> scanned(over?, page["next_cursor"], text(top))

      moved = moved(cursor["proofs"], resource, facts)
      cursor = %{cursor | "proofs" => moved}

      with {:ok, before, now} <- place_state(account, place, readers, now, facts) do
        now = %{now | "pages" => now["pages"] + 1}
        again = if now["next"] && now["pages"] < @pages, do: :again, else: :next
        cursor = put_in(cursor["places"][resource], now)
        cursor = if now["blind"], do: Map.put(cursor, "trouble", blind()), else: cursor
        {:ok, before ++ states, cursor, again}
      end
    end
  end

  # After a whole read that found nothing, all there is came later, however long ago that was.
  defp down_to(%{"mark" => "" <> mark}, _top), do: overlap(time(mark))
  defp down_to(%{"empty" => true}, _top), do: nil
  defp down_to(_first_read, top), do: overlap(top)

  # An answer without an issue moves no mark.
  defp scanned(now, true, _next, top) do
    mark = text(latest([time(now["mark"]), time(top)]))

    now
    |> Map.drop(~w(next top telling))
    |> Map.merge(%{"mark" => mark, "empty" => mark == nil, "told" => now["telling"]})
  end

  defp scanned(now, false, next, top), do: Map.merge(now, %{"next" => next, "top" => top})

  defp mark(facts),
    do: "#{facts["last_seen"]}|#{facts["count"]}|#{facts["status"]}|#{facts["regressed"]}"

  defp moved(proofs, place, facts) do
    for one <- facts,
        resource = "#{place}/#{one["id"]}",
        proof = proofs[resource],
        reduce: proofs do
      proofs ->
        mark = "#{one["last_seen"]}|#{one["count"]}"

        if proof["mark"] == mark,
          do: proofs,
          else: Map.put(proofs, resource, Map.merge(proof, %{"mark" => mark, "moved" => true}))
    end
  end

  defp state(resource, facts),
    do: %{kind: "issue.state", resource: resource, subject: facts["id"], facts: facts}

  defp place_state(account, {resource, project, _environment} = place, readers, now, facts) do
    new? =
      Enum.any?(facts, fn one ->
        newest = overlap(time(now["newest"]))
        first = time(one["first_seen"])

        one["id"] not in (now["ids"] || []) and
          (newest == nil or not DateTime.before?(first, newest))
      end)

    if new? or readers -- (now["readers"] || []) != [] or older?(now["at"], @place_seconds) do
      query = %{"query" => "", "sort" => "new"}

      with {:ok, %{"items" => issues}} <- issues(account, place, query, nil),
           {:ok, firsts} <- firsts(issues, project),
           {:ok, %{"items" => releases} = page} <-
             ask(account, "releases_list", params(place)) do
        newest = firsts |> Enum.map(&elem(&1, 1)) |> latest()
        ids = for {id, at} <- firsts, not DateTime.before?(at, overlap(newest)), do: id

        facts =
          fitting(
            %{
              "newest_at" => text(newest),
              "newest_ids" => ids,
              "since" => now["since"],
              "last_seen" => now["last_seen"]
            },
            for(release <- releases, one = release(release), do: one),
            page["next_cursor"] != nil
          )

        now =
          Map.merge(now, %{
            "at" => text(DateTime.utc_now()),
            "newest" => text(newest),
            "ids" => ids,
            "blind" => Enum.any?(issues, &blind?(&1, project)),
            "readers" => readers
          })

        {:ok, [%{kind: "place.state", resource: resource, subject: "place", facts: facts}], now}
      end
    else
      {:ok, [], now}
    end
  end

  # With no time at all a project would look as if it had no issue, and each one as new.
  defp firsts(issues, project) do
    ours = Enum.filter(issues, &in_project?(&1, project))
    firsts = for issue <- ours, at = time(issue["lifetime"]["firstSeen"]), do: {issue["id"], at}
    if ours != [] and firsts == [], do: {:error, blind()}, else: {:ok, firsts}
  end

  # Those of this read, and those that are in none since their last event has no time.
  defp told_of(items, new),
    do: Enum.map(new, &elem(&1, 0)) ++ Enum.filter(items, &(time(&1["lastSeen"]) == nil))

  defp blind?(issue, project) do
    in_project?(issue, project) and
      (time(issue["lifetime"]["firstSeen"]) == nil or not counted?(issue["filtered"] || issue) or
         number(issue["filtered"]["userCount"] || issue["userCount"]) == nil)
  end

  defp blind,
    do:
      "Sentry sent some issues without a time or a number that Ontic can read. They are left out."

  # What has events says how many and when the last one came.
  defp counted?(one), do: number(one["count"]) != nil and time(one["lastSeen"]) != nil

  # A reader has to see that some are missing, or it takes a missing release for none.
  defp fitting(facts, releases, more?) do
    kept = releases |> Enum.take(@releases) |> fit(&Map.put(facts, "releases", &1))
    cut? = more? or length(kept) < length(releases)
    Map.merge(facts, %{"releases" => kept, "releases_cut" => cut?})
  end

  # The newest stand first, so the oldest go.
  defp fit(list, facts) do
    if list == [] or byte_size(Jason.encode!(facts.(list))) <= @facts_bytes,
      do: list,
      else: list |> Enum.drop(-1) |> fit(facts)
  end

  defp release(release) do
    if version = fits(release["version"], @release) do
      %{
        "version" => version,
        "created_at" => time_text(release["dateCreated"]),
        # Sentry often knows no deploy. An event of a release shows that it runs.
        "last_event" => time_text(release["lastEvent"]),
        "commit" => fits(release["lastCommit"]["id"], @release),
        "deploy" => fits(release["lastDeploy"]["environment"], @release),
        "deployed_at" => time_text(release["lastDeploy"]["dateFinished"])
      }
    end
  end

  ## An issue

  defp facts(issue, project, account) do
    counted = issue["filtered"] || issue
    short = fits(issue["shortId"], @short)

    if in_project?(issue, project) and not blind?(issue, project) and short != nil do
      %{
        "id" => issue["id"],
        "short_id" => short,
        "project_id" => project,
        "count" => number(counted["count"]),
        "users" => number(counted["userCount"] || issue["userCount"]),
        "level" => fits(issue["level"], @word),
        "status" => fits(issue["status"], @word),
        "regressed" => issue["substatus"] == "regressed",
        "first_seen" => time_text(issue["lifetime"]["firstSeen"]),
        "last_seen" => time_text(issue["lastSeen"]),
        "url" => url(issue["permalink"], account.workspace),
        "exception_type" => fits(issue["exceptionType"], @type_name),
        "file" => fits(issue["file"], @file_name)
      }
    end
  end

  defp in_project?(issue, project), do: to_string(issue["project"]["id"]) == project

  # One number that is none leaves out its issue. It must not stop the reads of the whole login.
  defp number(number) when is_integer(number), do: number

  defp number(text) when is_binary(text) do
    case Integer.parse(text) do
      {number, ""} -> number
      _no_number -> nil
    end
  end

  defp number(_other), do: nil

  # On the host of the organization or below it, and of an issue.
  defp url("" <> url, workspace) do
    [host | _organization] = String.split(workspace, "/")
    uri = URI.parse(url)

    if uri.scheme == "https" and uri.userinfo == nil and uri.query == nil and uri.fragment == nil and
         is_binary(uri.host) and (uri.host == host or String.ends_with?(uri.host, "." <> host)) and
         (uri.path || "") =~ ~r/\A[a-z0-9_\/-]*\/issues\/\d{1,19}\/\z/,
       do: url
  end

  defp url(_none, _workspace), do: nil

  defp fits("" <> text, pattern), do: if(text =~ pattern, do: text)
  defp fits(_none, _pattern), do: nil

  ## A proof

  defp proof(account, {resource, project, environment, id}, readers, cursor) do
    had = cursor["proofs"][resource]
    place = {resource, project, environment}

    with {:ok, short} <- short(account, had, project, id),
         {:ok, facts} <- proven(account, place, id, short) do
      now =
        Map.merge(had, %{
          "at" => facts["read_at"],
          "short" => short,
          "moved" => false,
          "readers" => readers
        })

      state = %{kind: @proof, resource: resource, subject: id, facts: facts}
      {:ok, [state], put_in(cursor["proofs"][resource], now), :next}
    end
  end

  defp short(_account, %{"short" => short}, _project, _id), do: {:ok, short}

  defp short(account, _had, project, id) do
    case ask(account, "issue_get", %{"issue" => id}) do
      {:wait, _seconds, _words} = wait ->
        wait

      {:error, _words} = error ->
        error

      {:ok, %{"items" => [%{"id" => ^id} = issue]}} ->
        short = fits(issue["shortId"], @short)

        if short && in_project?(issue, project),
          do: {:ok, short},
          else: {:error, "That issue is not in this project."}

      {:ok, _other} ->
        {:error, "That issue is not in this project."}
    end
  end

  # Without exactly this issue of this project nothing more is asked.
  defp proven(account, {_resource, project, environment} = place, id, short) do
    read_at = DateTime.utc_now()
    base = %{"environment" => environment, "read_at" => text(read_at), "complete" => false}
    query = &%{"query" => &1, "sort" => "date"}

    with {:ok, %{"items" => items}} <- issues(account, place, query.("issue:#{short}"), nil) do
      case items do
        [%{"id" => ^id} = issue] ->
          if in_project?(issue, project),
            do: counted(account, place, issue, Map.put(base, "short_id", short), read_at),
            else: {:ok, base}

        _none_or_other ->
          {:ok, base}
      end
    end
  end

  defp counted(account, place, %{"id" => id} = issue, base, read_at) do
    {_resource, _project, environment} = place
    asked = %{"issue" => id, "environment" => [environment]}
    query = %{"query" => "issue:#{base["short_id"]} !has:release", "sort" => "date"}

    with {:ok, %{"items" => values} = page} <- ask(account, "issue_releases", asked),
         {:ok, %{"items" => without}} <- issues(account, place, query, nil),
         whole = issue["filtered"] || issue,
         without = for(%{"id" => ^id} = one <- without, do: one["filtered"] || one),
         values = tagged(values, without),
         :ok <- readable([whole | without] ++ Enum.take(values, @releases)) do
      {named, unnamed} =
        values |> Enum.take(@releases) |> Enum.split_with(&fits(&1["value"], @release))

      base =
        Map.merge(base, %{
          "total" => number(whole["count"]),
          "last_seen" => time_text(whole["lastSeen"]),
          "no_release" => summed(without ++ unnamed)
        })

      kept = fit(named, &Map.put(base, "by_release", by_release(&1)))
      more? = page["next_cursor"] != nil or length(values) > @releases
      cut? = length(kept) < length(named)

      {:ok,
       Map.merge(base, %{
         "by_release" => by_release(kept),
         "covers_from" => covers_from(kept, more? or cut?, read_at),
         "complete" => unnamed == []
       })}
    end
  end

  # The events without a release are the answer to `!has:release` and also a row without a value.
  # mcpd sends no value for a name it refuses either, so only the row that equals the answer goes.
  defp tagged(values, [one]) do
    untagged = &{&1["value"], number(&1["count"]), unix(time(&1["lastSeen"]))}
    same = untagged.(Map.put(one, "value", nil))
    List.delete(values, Enum.find(values, &(untagged.(&1) == same)))
  end

  defp tagged(values, _none), do: values

  defp unix(nil), do: nil
  defp unix(at), do: DateTime.to_unix(at)

  # A release without its time would look quiet, so then there is no proof at all.
  defp readable(counted) do
    if Enum.all?(counted, &counted?/1),
      do: :ok,
      else:
        {:error,
         "Sentry sent a release without a time or a number that Ontic can read. The issue has no proof now."}
  end

  defp by_release(values), do: Map.new(values, &{&1["value"], summed([&1])})

  defp summed(values) do
    last = values |> Enum.map(&time(&1["lastSeen"])) |> latest()

    %{
      "count" => values |> Enum.map(&number(&1["count"])) |> Enum.sum(),
      "last_seen" => text(last)
    }
  end

  # From here on every release with an event is in the list.
  defp covers_from([], true, read_at), do: text(read_at)
  defp covers_from(kept, true, _read_at), do: time_text(List.last(kept)["lastSeen"])
  defp covers_from(_all, false, read_at), do: read_at |> DateTime.add(-@kept_days, :day) |> text()

  ## Asking

  defp issues(account, place, query, next) do
    query = query |> Map.merge(params(place)) |> Map.put("limit", @limit)
    ask(account, "issues_list", with_cursor(query, next))
  end

  defp params({_resource, project, environment}),
    do: %{"project" => [project], "environment" => [environment]}

  defp with_cursor(params, nil), do: params
  defp with_cursor(params, next), do: Map.put(params, "cursor", next)

  defp ask(account, operation, params) do
    case Mcpd.ask(@service, account, operation, params) do
      {:refused, "operation_not_allowed", _words} -> {:error, outdated()}
      {kind, words} when kind in [:sign_in, :error] -> {:error, words}
      {:refused, code, words} -> {:error, refused(code, words, params)}
      answer -> answer
    end
  end

  # mcpd does not say which project it is, and silence would read as a project without errors.
  defp refused("forbidden", _words, %{"project" => [project]}) do
    "The Sentry login on #{Instances.name()} may not read the project #{project}. " <>
      "What goes wrong in it is not known."
  end

  defp refused(_code, words, _params), do: words

  defp outdated,
    do: "mcpd on #{Instances.name()} cannot watch a Sentry project yet. Update it there."

  ## Times

  @doc "Two minutes before `at`, since issues can come late."
  @spec overlap(DateTime.t() | nil) :: DateTime.t() | nil
  def overlap(nil), do: nil
  def overlap(at), do: DateTime.add(at, -@overlap_seconds)

  @doc "The latest of `times`, nil when there is none."
  @spec latest([DateTime.t() | nil]) :: DateTime.t() | nil
  def latest(times), do: times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

  @doc "The time that Sentry or a cursor wrote, or nil."
  @spec time(term()) :: DateTime.t() | nil
  def time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> %{at | microsecond: {elem(at.microsecond, 0), 6}}
      _no_time -> nil
    end
  end

  def time(_other), do: nil

  @doc "`at` as a cursor keeps it."
  @spec text(DateTime.t() | nil) :: String.t() | nil
  def text(nil), do: nil
  def text(at), do: DateTime.to_iso8601(at)

  defp time_text(text), do: text |> time() |> text()
end
