defmodule OnticWeb.LinkedTelemetry do
  @moduledoc """
  How full a linked machine is and who works on it (ontic.web.shell.req.host_telemetry).

  `OnticWeb.Peer.TelemetryController` answers with `answer/3`, and `read/2` asks it from the
  other side, only while a page there shows it. The figures say nothing of a domain. An agent
  crosses only over a link that serves its domain, and one with no domain only over a link
  that serves both. The answer never says that it left somebody out.

  Who asks with `since`, the newest slot it has, gets the history from there on
  (ontic.platform.host_history). It holds the agents alone that the link may know. What others
  took is only in the machine's totals, as all else that runs there. An older Ontic asks
  without, and gets none.
  """
  alias Ontic.Fleet.{Peer, Shown}
  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias Ontic.Ops.HostTelemetry.History

  @path "/peer/v1/operator/telemetry"
  @wait_ms to_timeout(second: 4)
  # The page says how many more there are.
  @named 5
  # With the history every agent has its row.
  @most 50
  @text 200
  @max_bytes 2 ** 60

  @domains [:work, :personal]
  @harnesses [:claude, :codex, :antigravity, :grok]

  ## The machine that answers

  @doc """
  What the linked machine `peer` may know, over a link for `domains`, with the columns from the
  slot `since` on, or no history with nil.
  """
  @spec answer(String.t(), [:work | :personal], integer() | nil) :: map()
  def answer(peer, domains, since \\ nil) do
    reading = HostTelemetry.look(peer)
    working = shared(reading.working || [], domains)
    named = if since, do: @most, else: @named

    answer = %{
      "telemetry" => HostTelemetry.to_json(reading),
      "working" => working |> Enum.take(named) |> Enum.map(&agent_json/1),
      "working_count" => length(working)
    }

    if since,
      do: Map.put(answer, "history", history_json(HostTelemetry.history(), domains, since)),
      else: answer
  end

  @doc "The columns of `history` from the slot `since` on, as a link for `domains` may know them."
  @spec history_json(History.t(), [:work | :personal], integer()) :: map()
  def history_json(history, domains, since) do
    # A clock that was set back has nothing after the slot they know.
    since = if since > History.newest(history), do: 0, else: since
    columns = Enum.filter(history.columns, &(&1.slot >= since))
    named = history.names |> Map.values() |> shared(domains) |> Map.new(&{&1.session_id, &1})
    ids = for %{agents: %{} = agents} <- columns, {id, _took} <- agents, uniq: true, do: id

    %{
      "domains" => Enum.uniq(domains),
      "columns" => Enum.map(columns, &column_json(&1, named)),
      "names" => for(id <- ids, agent = named[id], do: name_json(agent))
    }
  end

  defp column_json(column, named) do
    json = %{
      "slot" => column.slot,
      "load" => column.load,
      "state" => Atom.to_string(column.band),
      "telemetry" => HostTelemetry.to_json(column.reading)
    }

    if agents = column.agents,
      do:
        Map.put(
          json,
          "agents",
          for({id, took} <- agents, is_map_key(named, id), do: [id, took.cpu, took.rss])
        ),
      else: json
  end

  defp name_json(agent) do
    agent
    |> Map.take([:session_id, :slug, :name, :harness, :model, :domain])
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  @doc "Those of `working` that a link for `domains` may know."
  @spec shared([map()], [:work | :personal]) :: [map()]
  def shared(working, domains) do
    case Enum.uniq(domains) do
      [_work, _personal] -> working
      [only] -> Enum.filter(working, &(&1.domain == only))
      [] -> []
    end
  end

  defp agent_json(agent) do
    agent
    |> Map.take([:session_id, :slug, :name, :harness, :model, :doing, :command?, :cpu, :rss])
    |> Map.put(:domain, agent.domain)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  ## The machine that asks

  @doc """
  The reading of the linked machine `name` now and its history from the slot `since` on, which is
  nil from an older Ontic. Nil when it did not answer.
  """
  @spec read(String.t(), integer()) :: {HostTelemetry.t(), History.t() | nil} | nil
  def read(name, since \\ 0) do
    with %{allowed_domains: allowed} <- Shown.get(name),
         {:ok, req} <- Peer.rpc(name),
         {:ok, %Req.Response{status: 200, body: body}} <-
           Req.get(req,
             url: @path,
             params: [since: since],
             redirect: false,
             receive_timeout: @wait_ms
           ),
         %{} = json <- decoded(body) do
      sent = json["working"] |> List.wrap() |> Enum.take(@most)

      working =
        for %{} = row <- sent,
            agent = agent(row),
            agent.domain in [nil | allowed],
            do: agent

      reading =
        json["telemetry"]
        |> HostTelemetry.from_json()
        |> Map.put(:working, working)
        |> Map.put(:more, more(json["working_count"], sent))

      {reading, history(json["history"], allowed)}
    else
      _away -> nil
    end
  end

  # One that makes no sense is left out alone.
  defp history(%{"columns" => columns} = json, allowed) when is_list(columns) do
    names =
      for %{} = row <- Enum.take(List.wrap(json["names"]), @most * History.columns()),
          agent = agent(row),
          agent.domain in [nil | allowed],
          into: %{},
          do:
            {agent.session_id,
             Map.take(agent, [:session_id, :slug, :name, :harness, :model, :domain])}

    columns =
      for %{"slot" => slot} = row when is_integer(slot) and slot > 0 <-
            Enum.take(columns, History.columns()),
          do: column(row, slot, names)

    domains =
      for domain <- @domains,
          domain in allowed and Atom.to_string(domain) in List.wrap(json["domains"]),
          do: domain

    columns = columns |> Enum.uniq_by(& &1.slot) |> Enum.sort_by(& &1.slot, :desc)
    if columns != [], do: %{History.new() | columns: columns, names: names, domains: domains}
  end

  defp history(_older, _allowed), do: nil

  defp column(row, slot, names) do
    agents =
      if is_list(row["agents"]) do
        for ["" <> _ = id, cpu, rss] <- Enum.take(row["agents"], @most),
            is_map_key(names, id),
            into: %{},
            do: {id, %{cpu: share(cpu), rss: bytes(rss)}}
      end

    reading = HostTelemetry.from_json(row["telemetry"])
    History.column(slot, reading, load(row["load"]), agents, HostLoad.state(row["state"]))
  end

  defp load(n) when is_number(n) and n >= 0 and n < 1_000, do: n / 1
  defp load(_none), do: nil

  # Those the other machine did not name. One left out here is no more, or the page would tell.
  defp more(n, sent) when is_integer(n) and n > length(sent) and n < 10_000, do: n - length(sent)
  defp more(_none, _sent), do: 0

  defp decoded(%{} = body), do: body

  defp decoded(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _why} -> nil
    end
  end

  defp agent(json) do
    harness = atom(json["harness"], @harnesses)
    name = text(json["name"])

    if harness && name,
      do: %{
        # The columns name an agent by its session. An older Ontic says none.
        session_id: text(json["session_id"]) || text(json["slug"]) || name,
        slug: text(json["slug"]),
        name: name,
        harness: harness,
        model: text(json["model"]),
        doing: text(json["doing"]),
        command?: json["command?"] == true,
        cpu: share(json["cpu"]),
        rss: bytes(json["rss"]),
        domain: atom(json["domain"], @domains)
      }
  end

  defp atom(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp text("" <> _ = value) when value != "", do: String.slice(value, 0, @text)
  defp text(_none), do: nil

  defp share(n) when is_number(n) and n >= 0 and n <= 1, do: n / 1
  defp share(_odd), do: nil

  defp bytes(n) when is_integer(n) and n >= 0 and n <= @max_bytes, do: n
  defp bytes(_odd), do: 0
end
