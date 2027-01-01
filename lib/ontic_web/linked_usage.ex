defmodule OnticWeb.LinkedUsage do
  @moduledoc """
  The quota pauses and the tools of linked machines, on /usage (ontic.web.shell.req.linked_usage).

  `OnticWeb.Peer.UsageController` answers with `answer/2`, in the domains the link serves,
  and `read/3` asks it from the other side, only while the owner has the page open. What
  comes back has the shape of `Ontic.Usage.Summary.load/3`, so the same components draw both.
  Only sums cross, with the names of logins, projects, tools and paused agents. A cost or a token
  count that a program did not report stays unknown, never zero.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Domains, Repo}
  alias Ontic.Fleet.{Answer, Peer, Remote, Shown, Store}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Usage.Summary
  alias OnticWeb.Peer.Scope
  alias OnticWeb.UsageLive.Spend

  @path "/peer/v1/operator/usage"
  @wait_ms to_timeout(second: 10)

  @domains [:work, :personal]
  @harnesses [:claude, :codex, :antigravity, :grok]
  @counts ~w(turns sessions input cache_read cache_write output)a
  @tool_counts ~w(calls failed denied ms asked waited_ms)a
  @most_tools 200
  @first ~U[2000-01-01 00:00:00.000000Z]

  ## The machine that answers

  @doc """
  What sessions here spent, as a link for `domains` may know it. A link for one domain
  counts a session only when its project and its login are both of that domain.
  """
  @spec answer(map(), [:work | :personal]) :: {:ok, map()} | {:error, String.t()}
  def answer(params, domains) do
    range = Enum.find(Summary.ranges(), &(Atom.to_string(&1) == params["range"]))
    asked = atom(params["domain"], @domains)

    if range,
      do:
        {:ok, range |> load(asked, Enum.uniq(domains)) |> to_json() |> in_period(params, domains)},
      else: {:error, "Name a range: day, week or month."}
  end

  # The tools for the time that the page there shows. An older Ontic there names none.
  defp in_period(json, %{"period" => period} = params, domains) do
    case Spend.picks(params) do
      %{period: ^period} ->
        {from, _to} = times = Spend.range(period)
        tools = tools_json(times, from, atom(params["domain"], @domains), Enum.uniq(domains))
        Map.merge(json, %{"period" => period, "tools" => tools})

      _unknown ->
        json
    end
  end

  defp in_period(json, _params, _domains), do: json

  defp tools_json(times, _from, asked, [_work, _personal]),
    do: times |> Summary.tools_in(asked || :all) |> tools_json()

  defp tools_json(times, from, asked, [only]) when asked in [nil, only],
    do: times |> Summary.tools_in(only, sessions: shared(only, from || @first)) |> tools_json()

  defp tools_json(times, _from, _other, _domains),
    do: times |> Summary.tools_in(:all, sessions: []) |> tools_json()

  defp tools_json(tools) do
    %{
      "rows" =>
        tools.rows |> Enum.take(@most_tools) |> Enum.map(&Map.take(&1, [:tool | @tool_counts])),
      "from" => tools.from
    }
  end

  defp load(range, asked, [_work, _personal]), do: Summary.load(range, asked || :all)

  defp load(range, asked, [only]) when asked in [nil, only] do
    now = DateTime.utc_now()

    summary =
      Summary.load(range, only, now: now, sessions: shared(only, Summary.since(range, now)))

    %{summary | by_project: Enum.filter(summary.by_project, &(&1.domain in [nil, only]))}
  end

  defp load(range, _other, _domains), do: Summary.load(range, :all, sessions: [])

  defp shared(only, since) do
    used = from t in Turn, where: t.started_at >= ^since, select: t.session_id

    sessions =
      Repo.all(
        from s in Session,
          where: s.domain == ^only,
          where: s.id in subquery(used) or (s.end_reason == :quota and s.ended_at >= ^since)
      )

    logins =
      for login <- sessions |> Enum.map(&{&1.harness, &1.profile}) |> Enum.uniq(),
          Domains.shown?(only, login),
          do: login

    for s <- Scope.of_domain(sessions, only), {s.harness, s.profile} in logins, do: s.id
  end

  defp to_json(summary) do
    %{
      "since" => summary.since,
      "ran_ms" => summary.ran_ms,
      "tools" => tools_json(summary.tools),
      "by_profile" => Enum.map(summary.by_profile, &row_json(&1, [:harness, :profile, :domain])),
      "by_project" => Enum.map(summary.by_project, &row_json(&1, [:slug, :name, :domain])),
      "pauses" =>
        for pause <- summary.pauses do
          pause
          |> Map.take([:id, :harness, :profile, :domain, :ended_at, :reset_at, :agent])
          |> Map.put(:mark, mark_json(pause.mark))
        end
    }
  end

  defp row_json(row, names) do
    row |> Map.take(names ++ @counts ++ [:cost_usd]) |> Map.put(:reported, row.reported?)
  end

  defp mark_json(%{shape: shape, hue: hue}), do: %{shape: shape, hue: hue}
  defp mark_json(_mark), do: nil

  ## The machine that asks

  @doc """
  Every linked machine with something under `focus`, with nil when it can be asked now, else
  why its activity is not here.
  """
  @spec machines(Summary.focus()) :: [{String.t(), String.t() | nil}]
  def machines(focus) do
    for %{enabled: true, allowed_domains: [_ | _] = allowed} = peer <- Shown.list(),
        focus == :all or focus in allowed,
        do: {peer.name, silent(peer)}
  end

  defp silent(%{status: :online, name: name} = peer) do
    if Ontic.Fleet.Protocol.too_old?(peer),
      do: "#{name} runs an older Ontic, so its pauses and tools are not shown."
  end

  defp silent(%{name: name}), do: away(name)
  defp away(name), do: "#{name} is out of reach, so its pauses and tools are not shown."

  @doc "What the limits of linked machines leave out, one line per machine with something to say."
  @spec limit_notes() :: [{String.t(), String.t()}]
  def limit_notes do
    for %{enabled: true, name: name} = peer <- Store.list(), note = limit_note(name, peer) do
      {name, note}
    end
  end

  defp limit_note(name, %{status: :online, snapshot: %{} = snapshot}) do
    if not is_list(snapshot["logins"]),
      do: "#{name} runs an older Ontic, so its logins are not shown."
  end

  defp limit_note(name, %{snapshot: %{"logins" => [_ | _]}}),
    do: "#{name} is out of reach. Its limits are the last it sent."

  defp limit_note(name, _peer), do: "#{name} is out of reach, so its logins are not shown."

  @doc """
  What the sessions of the machine `name` did over `range` under `focus`, or why nobody knows. With
  a `period` of Spend its tools are those of that time, and nil when its Ontic is too old for it.
  """
  @spec read(String.t(), Summary.range(), Summary.focus(), String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def read(name, range, focus, period \\ nil) do
    params = if focus == :all, do: [range: range], else: [range: range, domain: focus]
    params = if period, do: [{:period, period} | params], else: params

    with %{allowed_domains: allowed} <- Shown.get(name),
         {:ok, req} <- Peer.rpc(name),
         {:ok, %Req.Response{} = response} <-
           Req.get(req, url: @path, params: params, redirect: false, receive_timeout: @wait_ms) do
      case {response.status, decoded(response.body)} do
        {200, %{"by_profile" => profiles, "by_project" => projects} = body}
        when is_list(profiles) and is_list(projects) ->
          body = if period in [nil, body["period"]], do: body, else: Map.delete(body, "tools")
          {:ok, summary(name, body, allowed)}

        {200, _other} ->
          {:error, "#{name} answered in a way Ontic could not read."}

        _refused ->
          {:error, Answer.words(response)}
      end
    else
      {:error, %{reason: :timeout}} -> {:error, "#{name} did not answer in time."}
      _offline -> {:error, away(name)}
    end
  end

  defp decoded(%{} = body), do: body

  defp decoded(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _why} -> nil
    end
  end

  defp summary(name, body, allowed) do
    profiles =
      for %{} = json <- body["by_profile"], row = row(json), row.domain in [nil | allowed] do
        Map.merge(row, %{
          harness: atom(json["harness"], @harnesses),
          profile: text(json["profile"])
        })
      end

    projects =
      for %{} = json <- body["by_project"], row = row(json), row.domain in [nil | allowed] do
        slug = text(json["slug"])
        path = slug && Remote.project_path(name, slug)
        Map.merge(row, %{slug: slug, name: text(json["name"]) || slug, path: path})
      end

    %{
      since: time(body["since"]),
      ran_ms:
        with(ms when is_integer(ms) <- body["ran_ms"], do: count(ms), else: (_older -> nil)),
      tools: tools(body["tools"]),
      totals: Summary.totals(profiles),
      by_profile: profiles,
      by_project: projects,
      pauses:
        for(
          %{"id" => id} = json when is_binary(id) <- List.wrap(body["pauses"]),
          pause = pause(name, json),
          pause.domain in [nil | allowed],
          do: pause
        )
    }
  end

  # Nil from an older Ontic, which does not count them.
  defp tools(%{"rows" => rows} = json) when is_list(rows) do
    rows =
      for %{} = row <- Enum.take(rows, @most_tools), tool = text(row["tool"]) do
        @tool_counts
        |> Map.new(&{&1, count(row[Atom.to_string(&1)])})
        |> Map.put(:tool, String.slice(tool, 0, 120))
      end

    rows |> Enum.uniq_by(& &1.tool) |> Summary.tools_of(time(json["from"]))
  end

  defp tools(_older), do: nil

  defp row(json) do
    @counts
    |> Map.new(&{&1, count(json[Atom.to_string(&1)])})
    |> Map.merge(%{
      domain: atom(json["domain"], @domains),
      cost_usd: cost(json["cost_usd"]),
      reported?: json["reported"] == true
    })
  end

  defp pause(name, json) do
    reset_at = time(json["reset_at"])

    %{
      id: json["id"],
      path: Remote.session_path(name, json["id"]),
      harness: atom(json["harness"], @harnesses),
      profile: text(json["profile"]),
      domain: atom(json["domain"], @domains),
      agent: text(json["agent"]),
      mark: Remote.mark_of(json["mark"]) || :unknown,
      ended_at: time(json["ended_at"]),
      reset_at: reset_at,
      cleared?: reset_at != nil and DateTime.after?(DateTime.utc_now(), reset_at)
    }
  end

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_none), do: 0

  # JSON carries numbers of any size, and one too big for a float raises.
  defp cost(n) when is_number(n) and n >= 0 and n <= 1.0e12, do: n / 1
  defp cost(_none), do: nil

  defp atom(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_none), do: nil

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _bad -> nil
    end
  end

  defp time(_none), do: nil
end
