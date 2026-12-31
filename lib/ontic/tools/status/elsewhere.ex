defmodule Ontic.Tools.Status.Elsewhere do
  @moduledoc """
  A tool's question to another of the owner's machines (ontic.tools.status_elsewhere,
  ontic.tools.reads_elsewhere): one GET through `Ontic.Fleet.AgentRpc` with the key of the caller's domain. It only reads.
  """
  alias Ontic.Fleet.AgentRpc
  alias Ontic.Tools.{Context, Schema}

  @doc "The argument that names the machine to read."
  @spec instance() :: map()
  def instance,
    do: Schema.str("The machine to read, by its peers.json name, when not this one.")

  @doc """
  What `tool` answers: `here`, or on the machine that `args` names, which answers it by
  `Ontic.Tools.ForLink`. A `path` in its answer leads there from here.
  """
  @spec read(String.t(), map(), Context.t(), String.t(), (-> result)) :: result
        when result: {:ok, map()} | {:error, String.t()}
  def read(tool, args, ctx, what, here) do
    instance = Schema.optional(args, "instance")

    if instance in [nil, Ontic.Instances.name()] do
      here.()
    else
      params =
        for {key, value} <- args, key != "instance", value not in [nil, ""], do: {key, value}

      with {:ok, answer} <- ask(instance, "/tools/" <> tool, Map.new(params), ctx, what),
           do: {:ok, Map.new(answer, fn {key, value} -> {key, there(value, instance)} end)}
    end
  end

  # An agent's page is only on its own machine.
  defp there(%{"path" => "/agents/" <> _} = row, _instance), do: Map.delete(row, "path")

  defp there(%{"path" => "/projects/" <> _ = path} = row, instance),
    do: Map.put(row, "path", "/instances/" <> instance <> path)

  defp there(rows, instance) when is_list(rows), do: Enum.map(rows, &there(&1, instance))
  defp there(value, _instance), do: value

  @doc """
  What `instance` answers at `path`, with its name and `read_at`, when it was asked, so that
  nobody repeats an old answer as a new one. `what` names the rows in a refusal.
  """
  @spec ask(String.t(), String.t(), map(), Context.t(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def ask(instance, path, params, ctx, what) do
    domain = if Context.work?(ctx), do: :work, else: :personal
    from = %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}

    with {:ok, peer} <- AgentRpc.peer(instance),
         {:ok, key} <- key_domain(domain, peer, what) do
      case AgentRpc.request(peer, key, :get, path, params, from) do
        {:ok, answer} ->
          {:ok, Map.merge(answer, %{"instance" => instance, "read_at" => DateTime.utc_now()})}

        {:cross_domain, other} ->
          {:error, "The #{what} on #{instance} are in the #{other} domain."}

        {:error, why} ->
          {:error, why}
      end
    end
  end

  @doc """
  The domain of the key for `peer`, whose rows `what` names in a refusal. A personal caller may
  use the work key of a machine that serves only work. A work session never borrows a personal key.
  """
  @spec key_domain(:work | :personal, map(), String.t()) ::
          {:ok, :work | :personal} | {:error, String.t()}
  def key_domain(domain, peer, what) do
    cond do
      domain in peer.allowed_domains ->
        {:ok, domain}

      domain == :work ->
        {:error, "#{peer.name} holds only personal #{what}, which a work session cannot list."}

      true ->
        {:ok, hd(peer.allowed_domains)}
    end
  end
end
