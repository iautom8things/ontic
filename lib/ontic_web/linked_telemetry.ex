defmodule OnticWeb.LinkedTelemetry do
  @moduledoc """
  How full a linked machine is and who works on it (ontic.web.shell.req.host_telemetry).

  `OnticWeb.Peer.TelemetryController` answers with `answer/2`, and `read/1` asks it from the
  other side, only while a page there shows it. The figures say nothing of a domain. An agent
  crosses only over a link that serves its domain, and one with no domain only over a link
  that serves both. The answer never says that it left somebody out.
  """
  alias Ontic.Fleet.{Peer, Store}
  alias Ontic.Ops.HostTelemetry

  @path "/peer/v1/operator/telemetry"
  @wait_ms to_timeout(second: 4)
  # The page says how many more there are.
  @named 5
  @text 200
  @max_bytes 2 ** 60

  @domains [:work, :personal]
  @harnesses [:claude, :codex, :antigravity, :grok]

  ## The machine that answers

  @doc "What the linked machine `peer` may know, over a link for `domains`."
  @spec answer(String.t(), [:work | :personal]) :: map()
  def answer(peer, domains) do
    reading = HostTelemetry.look(peer)
    working = shared(reading.working || [], domains)

    %{
      "telemetry" => HostTelemetry.to_json(reading),
      "working" => working |> Enum.take(@named) |> Enum.map(&agent_json/1),
      "working_count" => length(working)
    }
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
    |> Map.take([:slug, :name, :harness, :model, :doing, :command?, :cpu, :rss, :domain])
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  ## The machine that asks

  @doc "The reading of the linked machine `name` now, or nil when it did not answer."
  @spec read(String.t()) :: HostTelemetry.t() | nil
  def read(name) do
    with %{allowed_domains: allowed} <- Store.get(name),
         {:ok, req} <- Peer.rpc(name),
         {:ok, %Req.Response{status: 200, body: body}} <-
           Req.get(req, url: @path, redirect: false, receive_timeout: @wait_ms),
         %{} = json <- decoded(body) do
      working =
        for %{} = row <- Enum.take(List.wrap(json["working"]), @named),
            agent = agent(row),
            agent.domain in [nil | allowed],
            do: agent

      json["telemetry"]
      |> HostTelemetry.from_json()
      |> Map.put(:working, working)
      |> Map.put(:more, more(json["working_count"], working))
    else
      _away -> nil
    end
  end

  defp more(n, working) when is_integer(n) and n > length(working) and n < 10_000,
    do: n - length(working)

  defp more(_none, _working), do: 0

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
        session_id: text(json["slug"]) || name,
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
