defmodule Ontic.Tools.Status.Elsewhere do
  @moduledoc """
  A tool's call to another of the owner's machines through `Ontic.Fleet.AgentRpc`, with the key of
  the caller's domain. `read/5` and `ask/5` send one GET, which only reads
  (ontic.tools.status_elsewhere, ontic.tools.reads_elsewhere). `act/5` sends one POST, which that
  machine does once (ontic.tools.acts_elsewhere).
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

  @doc """
  What `tool` does: `here`, or on the machine that `args` names, which does it by
  `Ontic.Tools.ForLink.Acts`. When no answer comes back it is sent once more with the same id,
  and that machine answers what it did the first time.
  """
  @spec act(String.t(), map(), Context.t(), String.t(), (-> result)) :: result
        when result: {:ok, map()} | {:error, String.t()}
  def act(tool, args, ctx, what, here) do
    {instance, args} = Map.pop(args, "instance")

    if instance in [nil, "", Ontic.Instances.name()] do
      here.()
    else
      case post(instance, "/tools/" <> tool, args, ctx, what, Ecto.UUID.generate()) do
        {:ok, answer} ->
          answer = Map.new(answer, fn {key, value} -> {key, there(value, instance)} end)
          {:ok, Map.put(answer, "instance", instance)}

        {_unsure_or_refused, why} ->
          {:error, why}
      end
    end
  end

  @doc """
  Sends one act with `args` under the id `request`, and once more when no answer comes. `unsure`
  is an act that may have been done.
  """
  @spec post(String.t(), String.t(), map(), Context.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, String.t()} | {:unsure, String.t()}
  def post(instance, path, args, ctx, what, request) do
    # A read may borrow the key of the other domain. An act may not: it carries words there.
    with {:ok, peer, key} <- reached(instance, ctx, what),
         :ok <- own_domain(domain(ctx), key, instance, what) do
      params = %{"args" => args, "request" => request}
      send = fn -> AgentRpc.ask(peer, key, :post, path, params, from(ctx)) end

      case send.() do
        {:unsure, _why} -> again(send)
        answer -> told(answer, instance, what)
      end
    end
  end

  defp told({:cross_domain, other}, instance, what),
    do: {:error, "The #{what} on #{instance} are in the #{other} domain."}

  defp told(answer, _instance, _what), do: answer

  # The first one can have been done, whatever keeps the second one from an answer.
  defp again(send) do
    case send.() do
      {:ok, answer} -> {:ok, answer}
      # That machine says so itself when it broke off in between.
      {:error, "This may have been done." <> _ = why} -> {:unsure, why}
      {_other, why} -> {:unsure, "#{why} It may have been done there. Look before you try again."}
    end
  end

  defp own_domain(domain, domain, _instance, _what), do: :ok

  defp own_domain(domain, key, instance, what),
    do:
      {:error,
       "#{instance} holds only #{key} #{what}, which a #{domain} session cannot change from here."}

  defp domain(ctx), do: if(Context.work?(ctx), do: :work, else: :personal)

  defp from(ctx), do: %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}

  defp reached(instance, ctx, what) do
    with {:ok, peer} <- AgentRpc.peer(instance),
         {:ok, key} <- key_domain(domain(ctx), peer, what),
         do: {:ok, peer, key}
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
    with {:ok, peer, key} <- reached(instance, ctx, what) do
      case AgentRpc.request(peer, key, :get, path, params, from(ctx)) do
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
