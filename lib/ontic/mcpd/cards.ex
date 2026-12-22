defmodule Ontic.Mcpd.Cards do
  @moduledoc """
  Deciding mcpd cards from Ontic (ontic.outbox.decide_with_mcpd_digest,
  ontic.outbox.high_risk_short_name). Production callers: D2's sign-off
  objects (an Ontic hold's card through `Ontic.Holds.Sender.approve/3` and
  `deny/4`, another client's card here) and the Sender's resubmit on their
  tap.

  A decide names the hold ref for a card Ontic raised, or the card id for
  one another client raised, and carries the digest that came with mcpd's
  rendering (target, body, editor values) they were shown. Ontic never
  computes a digest. When mcpd refuses it, nothing was decided; the next
  poll's rendering replaces the old one for a fresh tap.

  A card mcpd marks high risk sends no approve until they have typed the
  target's short name, and the name goes to mcpd exactly as typed. Before
  boot reconcile has run, nothing is decided.
  """
  alias Ontic.Mcpd.{Client, Poller}

  @doc """
  Decides `card`, a rendering from `Ontic.Mcpd.Poller.cards/0`, as `actor`
  (their user session). Options: `:confirm` (the typed short name), `:hold`
  (decide by this hold ref), `:client` (passed to `Ontic.Mcpd.Client`;
  default the poller's) and `:ready?` (default: the poller's).
  """
  @spec decide(map(), :approve | :reject, String.t(), keyword()) ::
          {:ok, map()}
          | {:error,
             :short_name
             | :no_rendering
             | :not_ready
             | {:refused, String.t(), String.t()}
             | {:failing, String.t()}}
  def decide(card, decision, actor, opts \\ []) when decision in [:approve, :reject] do
    cond do
      not is_binary(card["digest"]) ->
        {:error, :no_rendering}

      decision == :approve and card["risk"] == "high" and blank?(opts[:confirm]) ->
        {:error, :short_name}

      not Keyword.get_lazy(opts, :ready?, &Poller.ready?/0) ->
        {:error, :not_ready}

      true ->
        card
        |> body(decision, actor, opts)
        |> Client.decide(Keyword.get_lazy(opts, :client, &Poller.client/0))
    end
  end

  defp body(card, decision, actor, opts) do
    ref =
      case {opts[:hold], card} do
        {ref, _card} when is_binary(ref) -> %{"hold" => ref}
        {nil, %{"client" => "ontic", "hold" => ref}} when is_binary(ref) -> %{"hold" => ref}
        {nil, card} -> %{"card" => card["id"]}
      end

    ref
    |> Map.merge(%{
      "decision" => if(decision == :approve, do: "approve", else: "reject"),
      "digest" => card["digest"],
      "actor" => actor
    })
    |> then(fn body ->
      if is_binary(opts[:confirm]), do: Map.put(body, "confirm", opts[:confirm]), else: body
    end)
  end

  defp blank?(name), do: not is_binary(name) or String.trim(name) == ""
end
