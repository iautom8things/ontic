defmodule Ontic.Workers.Host do
  @moduledoc """
  The Host saved for the Worker template: the linked machine that is asked first for a worker
  when nobody named one (ontic.workers.host).

  It runs there on the Worker template of that machine. The Host says itself whether it takes the
  work (`Ontic.Workers.Admission`, place "host"). What it does not take starts as it would
  without a Host, and the answer says why.
  """
  alias Ontic.{Agents, Threads}
  alias Ontic.Fleet.{Remote, Shown, Store}
  alias Ontic.Workers.Machines

  @template "worker"

  @doc "Whether `agent` is the template that every worker runs on."
  @spec template?(%{optional(atom()) => term(), slug: String.t() | nil}) :: boolean()
  def template?(agent), do: agent.slug == @template

  @doc "The linked machine that is the Host for workers, or nil when it is this one or none."
  @spec saved() :: String.t() | nil
  def saved, do: @template |> Agents.get() |> Threads.Host.saved()

  @doc """
  Why `host` cannot be asked for a worker of `domain` now, or nil. The rest is as in
  `Ontic.Workers.Machines.linked/4`.
  """
  @spec away(String.t(), atom(), :agent | :page, String.t() | nil, String.t() | nil) ::
          String.t() | nil
  def away(host, domain, from, begins \\ nil, effort \\ nil) do
    cond do
      why = Threads.Host.away(host, domain, from) ->
        why

      Remote.start_host?(Store.get(host)) != true ->
        older(host)

      host not in Enum.map(Machines.linked(domain, from, begins, effort), & &1.name) ->
        older(host)

      true ->
        nil
    end
  end

  defp older(host), do: "#{host} runs an older Ontic. Update it there."

  @doc "Why `host` takes no worker of any domain now, or nil."
  @spec away(String.t()) :: String.t() | nil
  def away(host) do
    domain = with %{allowed_domains: [first | _]} <- Shown.get(host), do: first
    away(host, domain, :page)
  end

  @doc "The line for a worker that did not go to its Host."
  @spec stayed(String.t(), String.t()) :: String.t()
  def stayed(host, why),
    do: "#{host} is the Host saved for workers, but this one did not start there. #{why}"
end
