defmodule OnticWeb.OutsideLinks do
  @moduledoc """
  The Jira issues, Slack messages and Sentry errors that agent prose names
  (ontic.web.threads.req.outside_links).

  A key is an id such as "HARBOR-12", which can be of Jira or of Sentry, or the address of one
  such thing without its query. `find/1` answers from the events that Ontic keeps for a week
  (`Ontic.Events.Record`) and from the incidents of watched Sentry projects. It asks none of the
  services. What it does not know stays as it was written.
  """
  import Ecto.Query, only: [dynamic: 2, from: 2]
  import Ontic.Repo.Dialect, only: [contains: 2]

  alias Ontic.Events.{Record, Source}
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sentry.{Incident, Link}
  alias Ontic.Stamp
  alias OnticWeb.PullLinks

  # With the edges of a ticket id. The last part has a digit.
  @id "[A-Z][A-Z0-9_]{0,31}(?:-[A-Z0-9_]{1,31}){0,4}-(?=[A-Z]{0,9}\\d)[A-Z0-9]{1,10}"
  @bare ~r"(?<![\w./@:&#-])#{@id}(?![\w/#-]|\.\w)"
  @whole ~r"\A#{@id}\z"
  @issue ~r"\A([A-Z][A-Z0-9_]{0,31})-\d{1,10}\z"
  @web ~r"https://[^\s<>()\[\]\"'`|\\]+"

  @host "[a-z0-9](?:[a-z0-9.-]{0,250}[a-z0-9])?"
  @jira ~r"\Ahttps://(#{@host})/browse/([A-Z][A-Z0-9_]{0,31}-\d{1,10})/?\z"
  @sentry ~r"\Ahttps://(#{@host})/(?:organizations/[\w-]{1,100}/)?issues/(\d{1,20}|#{@id})/?\z"
  @archive ~r"\Ahttps://#{@host}\.slack\.com/archives/([A-Z0-9]{5,20})/p(\d{10})(\d{6})/?\z"
  @client ~r"\Ahttps://app\.slack\.com/client/[A-Z0-9]{5,20}/([A-Z0-9]{5,20})/thread/\1-(\d{10})\.(\d{6})/?\z"

  @most_said 40

  @type key :: String.t()
  @type thing :: %{
          kind: :outside,
          service: :jira | :slack | :sentry,
          name: String.t(),
          who: String.t() | nil,
          at: DateTime.t() | nil,
          count: non_neg_integer() | nil,
          href: String.t(),
          scope: atom() | {atom(), String.t() | nil}
        }

  @doc "The ids of a text that may name an issue or an error, as {start, length, key}."
  @spec scan(String.t()) :: [{non_neg_integer(), pos_integer(), key()}]
  def scan(text) do
    for [{at, size}] <- Regex.scan(@bare, text, return: :index),
        do: {at, size, binary_part(text, at, size)}
  end

  @doc "Every key that `text` may name, by its id or its address."
  @spec keys(String.t()) :: [key()]
  def keys(text) do
    addresses =
      for [url] <- Regex.scan(@web, text), key = key(String.trim_trailing(url, ".")), do: key

    Enum.uniq(addresses ++ for({_at, _size, key} <- scan(text), do: key))
  end

  @doc "The key of the address `url`, or nil for one of anything else."
  @spec key(String.t()) :: key() | nil
  def key("https://" <> _ = url) do
    bare = url |> String.split(["?", "#"], parts: 2) |> hd() |> String.trim_trailing(",")
    if named(bare), do: bare
  end

  def key(_url), do: nil

  # What an address names.
  defp named(url) do
    cond do
      found = Regex.run(@jira, url) ->
        [_url, host, id] = found
        {:jira, host, id}

      found = Regex.run(@archive, url) || Regex.run(@client, url) ->
        [_url, channel, seconds, rest] = found
        {:slack, "message:#{channel}:#{seconds}.#{rest}"}

      found = Regex.run(@sentry, url) ->
        [_url, host, id] = found
        if String.contains?(host, "sentry"), do: {:sentry, id}

      true ->
        nil
    end
  end

  @doc "`url` when it is the address of a thing of `service`, else nil."
  @spec address(:jira | :slack | :sentry, String.t() | nil) :: String.t() | nil
  def address(service, "" <> url) do
    with "" <> bare <- key(url),
         true <- elem(named(bare), 0) == service,
         do: bare,
         else: (_ -> nil)
  end

  def address(_service, _none), do: nil

  @doc "What Ontic knows of each of `keys`, nil for one it does not."
  @spec find([key()]) :: %{key() => thing() | nil}
  def find([]), do: %{}

  def find(keys) do
    by_key = Map.new(keys, &{&1, if(&1 =~ @whole, do: {:id, &1}, else: named(&1))})
    named = Map.values(by_key)

    ids = for {:id, id} <- named, do: id
    issues = for(id <- ids, id =~ @issue, do: id) ++ for {:jira, _host, id} <- named, do: id
    events = issues(Enum.uniq(issues))

    sites =
      sites(for(id <- ids, [_, project] <- [Regex.run(@issue, id)], uniq: true, do: project))

    errors = errors(Enum.uniq(ids ++ for({:sentry, id} <- named, do: id)))
    messages = messages(for {:slack, record} <- named, do: record)

    Map.new(by_key, fn {key, named} ->
      {key,
       case named do
         {:id, id} -> only(List.wrap(issue(id, events, sites)) ++ (errors[id] || []))
         {:jira, host, id} -> events[{host, id}]
         {:sentry, id} -> only(errors[id] || [])
         {:slack, record} -> messages[record]
         nil -> nil
       end}
    end)
  end

  defp only(things) do
    case Enum.uniq_by(things, & &1.href) do
      [one] -> one
      _none_or_several -> nil
    end
  end

  ## Jira

  # The newest event of each issue, by its site and key.
  defp issues([]), do: %{}

  defp issues(ids) do
    from([r, s] in records("jira"),
      where: r.subject in ^ids and not is_nil(r.url),
      order_by: [asc: r.at],
      select: {r.subject, r.url, r.actor, r.at, s.domain}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {id, url, who, at, domain}, all ->
      with "" <> href <- address(:jira, url), {:jira, host, ^id} <- named(href) do
        Map.put(all, {host, id}, %{issue(id, host, domain) | who: said(who), at: at})
      else
        _other -> all
      end
    end)
  end

  # Where the issues of each project are, by the events of any of them. A login has one site.
  defp sites([]), do: %{}

  defp sites(projects) do
    from([r, s] in records("jira"),
      where: r.resource in ^projects and not is_nil(r.url),
      group_by: [r.resource, s.id, s.domain],
      select: {r.resource, min(r.url), s.domain}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {project, url, domain} ->
      with "" <> href <- address(:jira, url),
           {:jira, host, _id} <- named(href),
           do: [{project, {host, domain}}],
           else: (_ -> [])
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # An id does not say its site, so it links only while its project is known on one alone.
  defp issue(id, events, %{} = sites) do
    with [_, project] <- Regex.run(@issue, id),
         [{host, domain} | _] = places <- sites[project],
         [_one] <- Enum.uniq_by(places, &elem(&1, 0)) do
      events[{host, id}] || issue(id, host, domain)
    else
      _none_or_several -> nil
    end
  end

  defp issue(id, host, domain), do: thing(:jira, id, "https://#{host}/browse/#{id}", domain)

  ## Slack

  defp messages([]), do: %{}

  defp messages(records) do
    from([r, s] in records("slack"),
      where: r.key in ^records and not is_nil(r.url),
      select: {r.key, r.url, r.actor, r.resource, r.at, s.domain}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {key, url, who, place, at, domain} ->
      ["message", channel, _ts] = String.split(key, ":")

      with "" <> href <- address(:slack, url) do
        name = "#{said(who) || "A message"} in #{place(channel, place)}"
        [{key, %{thing(:slack, name, href, domain) | at: at}}]
      else
        _other -> []
      end
    end)
    |> Map.new()
  end

  defp place("D" <> _, _name), do: "a direct message"
  defp place(_channel, name) when name in [nil, ""], do: "a channel"
  defp place(channel, channel), do: "a channel"
  defp place(_channel, name), do: "#" <> (name |> String.trim_leading("#") |> said())

  ## Sentry

  defp errors([]), do: %{}

  # An incident says how often. Its error is a name that the project's own repo has
  # (`Ontic.Sentry.Known`). An event has a title from outside, so there the id is the name.
  defp errors(ids) do
    incidents =
      Repo.all(
        from i in Incident,
          join: l in Link,
          on: l.id == i.link_id,
          join: p in Project,
          on: p.id == l.project_id,
          where: (i.short_id in ^ids or i.sentry_issue_id in ^ids) and not is_nil(i.url),
          select: {i, p.domain, p.space_id}
      )

    known =
      for {i, domain, space} <- incidents,
          href = address(:sentry, i.url),
          name = i.exception_type || i.short_id,
          id <- [i.short_id, i.sentry_issue_id],
          id in ids,
          do: {id, %{thing(:sentry, name, href, {domain, space}) | count: i.count}}

    known = Enum.group_by(known, &elem(&1, 0), &elem(&1, 1))
    Map.merge(reported(ids -- Map.keys(known)), known)
  end

  defp reported([]), do: %{}

  defp reported(ids) do
    of_one =
      for id <- ids, id =~ ~r/\A\d+\z/, reduce: dynamic([r], r.subject in ^ids) do
        any -> dynamic([r], ^any or contains(r.key, ^"issue:#{id}:"))
      end

    rows =
      from([r, s] in records("sentry"),
        where: ^of_one,
        where: not is_nil(r.url) and not is_nil(r.subject),
        distinct: true,
        select: {r.subject, r.url, s.domain}
      )
      |> Repo.all()

    for {short, url, domain} <- rows, href = address(:sentry, url), reduce: %{} do
      all ->
        {:sentry, number} = named(href)
        one = thing(:sentry, short, href, domain)

        for id <- [short, number], id in ids, reduce: all do
          all -> Map.update(all, id, [one], &[one | &1])
        end
    end
  end

  defp records(provider),
    do:
      from(r in Record,
        join: s in Source,
        on: s.id == r.source_id,
        where: s.provider == ^provider
      )

  defp thing(service, name, href, scope),
    do: %{
      kind: :outside,
      service: service,
      name: name,
      who: nil,
      at: nil,
      count: nil,
      href: href,
      scope: scope
    }

  defp said(nil), do: nil

  defp said(words) do
    case words |> String.replace(~r/\s+/u, " ") |> String.trim() do
      "" -> nil
      words -> PullLinks.cut(words, @most_said)
    end
  end

  @doc "Whether Ontic knows no more of `thing` than where it is."
  @spec plain?(thing()) :: boolean()
  def plain?(%{service: :jira, at: nil}), do: true
  def plain?(_thing), do: false

  @doc """
  What stands in gray after `words`: the name of `thing` unless they hold it, then who changed an
  issue last and when, or how often an error came. This is the one place that says it.
  """
  @spec says(thing(), String.t()) :: String.t() | nil
  def says(thing, words) do
    name = if not String.contains?(words, thing.name), do: thing.name

    case Enum.reject([name | more(thing)], &is_nil/1) do
      [] -> nil
      said -> Enum.join(said, ", ")
    end
  end

  defp more(%{service: :jira, at: %DateTime{} = at, who: who}),
    do: ["#{who || "changed"} #{Stamp.at(at)}"]

  defp more(%{service: :sentry, count: 1}), do: ["once"]
  defp more(%{service: :sentry, count: n}) when is_integer(n), do: ["#{n} times"]
  defp more(_thing), do: []

  @doc "What the pointer shows over `thing`: a plain link says its key alone."
  @spec hover(thing()) :: String.t()
  def hover(%{service: :slack, at: %DateTime{} = at} = thing),
    do: "#{thing.name} #{Stamp.at(at)}"

  def hover(%{service: :jira, at: %DateTime{} = at} = thing) do
    by = if thing.who, do: " by #{thing.who}", else: ""
    "#{thing.name}, last change that Ontic heard of#{by} #{Stamp.at(at)}"
  end

  def hover(thing), do: thing.name
end
