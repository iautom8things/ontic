defmodule Ontic.Tools.Status.Elsewhere do
  @moduledoc """
  A status tool's question to another of the owner's machines (ontic.tools.status_elsewhere):
  one GET through `Ontic.Fleet.AgentRpc` with the key of the caller's domain. It only reads.
  """
  alias Ontic.Fleet.AgentRpc
  alias Ontic.Tools.Context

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

  # A personal caller may use the work key of a machine that serves only work. A work session
  # never borrows a personal key.
  defp key_domain(domain, peer, what) do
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
