defmodule OnticWeb.OpsController do
  @moduledoc """
  `/ops` routes on the agent endpoint, each behind the ops bearer
  (`OnticWeb.AgentRouter`).

    * GET /ops/ping answers when the bearer is right.
    * GET /ops/turns lists the sessions with a running turn, which
      bin/ontic-ship prints before a restart interrupts them. It reads
      "not installed" until the session runtime (C1) exports
      `Ontic.Runtime.running_turns/0`, so C1 needs no edit here.
    * GET /ops/quiet answers what a restart would cut off now, which
      bin/ontic-ship waits on before it restarts (`Ontic.Ops.Quiet`,
      ontic.deploy.req.ship_waits_for_quiet). `?except=<session id>` leaves
      out the session the ship runs from.
    * GET /ops/recovery answers how many of the agents a restart cut work
      again (`Ontic.Runtime.Recovery.Report`), which the updater waits for.
    * GET /ops/keep answers whether this temporary machine can be torn down
      (`Ontic.Fleet.Copies.Teardown`), with the words of what it waits for and of
      what would be lost. `ontic keep status` prints them. With `since`, a time, it goes
      by no look at Git that began before.
    * POST /ops/look changes the look as `{:system, :ops}` through
      `Ontic.Look.set/4` and answers with the new version
      (ontic.look.req.ops_endpoint). The JSON body:

          {"changes": [{"token": "spacing", "value": "5px"}],
           "what": "Roomier spacing", "ask": "optional", "expected_version": 3}

      Without `expected_version` it writes over whatever version is
      current. A stale version answers 409, a refused change 422.
  """

  use OnticWeb, :controller

  alias Ontic.Fleet.Copies.Teardown
  alias Ontic.Look
  alias Ontic.Ops.Quiet
  alias Ontic.Runtime.Recovery.Report

  @runtime Ontic.Runtime

  def ping(conn, _params), do: json(conn, %{pong: true})

  def turns(conn, _params), do: json(conn, %{running_turns: running_turns(@runtime)})

  def quiet(conn, %{"drain" => "1"} = params) do
    draining = Quiet.updating?()
    json(conn, Map.put(Quiet.report(except: params["except"]), :draining, draining))
  end

  def quiet(conn, params), do: json(conn, Quiet.report(except: params["except"]))

  def recovery(conn, _params) do
    json(conn, Map.put(Report.status(), :ready, Ontic.Runtime.Recovery.ready?()))
  end

  def keep(conn, %{"since" => text}) do
    case DateTime.from_iso8601(text) do
      {:ok, since, _offset} -> json(conn, kept(Teardown.status(since)))
      {:error, _why} -> conn |> put_status(400) |> json(%{error: "since is no time"})
    end
  end

  def keep(conn, _params), do: json(conn, kept(Teardown.status()))

  defp kept(status) do
    %{
      status
      | waits: Enum.map(status.waits, & &1.words),
        lost: Enum.map(status.lost, & &1.words)
    }
  end

  def look(conn, params) do
    changes = params |> Map.get("changes", []) |> List.wrap()
    meta = params |> Map.take(["what", "ask"]) |> Map.put("via", "ops")
    expected = Map.get(params, "expected_version") || Look.version()

    case Look.set({:system, :ops}, changes, meta, expected) do
      {:ok, %{version: version, warnings: warnings}} ->
        json(conn, %{
          version: version.n,
          who: version.who,
          what: version.what,
          diff: version.diff,
          warnings: Enum.map(warnings, & &1.message)
        })

      {:error, error} ->
        conn
        |> put_status(status(error))
        |> json(%{error: Look.message(error), details: details(error)})
    end
  end

  defp status({:stale, _current}), do: :conflict
  defp status(_error), do: :unprocessable_entity

  defp details({:stale, current}), do: %{current_version: current}
  defp details({:invalid, problems}), do: Enum.map(problems, &Map.take(&1, [:token, :reason]))
  defp details(_error), do: nil

  defp running_turns(runtime) do
    if Code.ensure_loaded?(runtime) and function_exported?(runtime, :running_turns, 0) do
      apply(runtime, :running_turns, [])
    else
      "not installed"
    end
  end
end
