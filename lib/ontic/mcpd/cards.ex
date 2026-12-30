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

  mcpd wants the target's short name with every approve of a card it marks high
  risk. The owner types it for a command on a production machine or database, and
  it goes to mcpd exactly as typed. Ontic sends the card's own name for a message
  and for a name nobody can type, so those take one tap. Before boot reconcile
  has run, nothing is decided.
  """
  alias Ontic.Mcpd.{Client, Poller}

  # Where people read what is sent, and the tools there that send it: "slack_post_message",
  # "jira_add_comment". A merge, a deletion or a setting is none of them.
  @mounts ~w(slack jira github gmail mail)
  @sends ~r/(\A|_)((add|create|post|send|write)_([a-z]+_)*(message|reply|comment|mail|email)|reply)\z/

  @doc "Whether a card writes to production: mcpd marks it high risk, and it is no message."
  @spec production?(map()) :: boolean()
  def production?(%{"risk" => "high"} = card), do: not message?(card)
  def production?(_card), do: false

  @doc """
  The short name the owner types before Approve, or nil when one tap is enough:
  no command on production, or a name nobody can type.
  """
  @spec typed_name(map()) :: String.t() | nil
  def typed_name(card) do
    name = card["short_name"]

    if production?(card) and is_binary(name) and name =~ ~r/\A[a-zA-Z0-9.-]{1,30}\z/,
      do: name
  end

  @doc "The name an approve of `card` carries: the `typed` one where the owner types it, else the card's own."
  @spec confirm(map(), String.t() | nil) :: String.t() | nil
  def confirm(%{"risk" => "high"} = card, typed),
    do: if(typed_name(card), do: typed, else: card["short_name"])

  def confirm(_card, _typed), do: nil

  # A draft's card carries its hold. Any other card is a message only when its tool says so.
  defp message?(%{"client" => "ontic", "hold" => ref}) when is_binary(ref), do: true

  defp message?(%{"mount" => mount, "tool" => tool}) when mount in @mounts and is_binary(tool),
    do: tool =~ @sends

  defp message?(_card), do: false

  @doc """
  Decides `card`, a rendering from `Ontic.Mcpd.Poller.cards/0`, as `actor`
  (their user session). Options: `:confirm` (the typed short name), `:hold`
  (decide by this hold ref), `:card_id` (decide this card and no other of its hold), `:client` (passed to `Ontic.Mcpd.Client`;
  default the poller's) and `:ready?` (default: the poller's).
  """
  @spec decide(map(), :approve | :reject | :withdraw, String.t(), keyword()) ::
          {:ok, map()}
          | {:error,
             :short_name
             | :no_rendering
             | :not_ready
             | {:refused, String.t(), String.t()}
             | {:failing, String.t()}}
  def decide(card, decision, actor, opts \\ [])
      when decision in [:approve, :reject, :withdraw] do
    cond do
      not is_binary(card["digest"]) ->
        {:error, :no_rendering}

      decision == :approve and typed_name(card) != nil and blank?(opts[:confirm]) ->
        {:error, :short_name}

      not Keyword.get_lazy(opts, :ready?, &Poller.ready?/0) ->
        {:error, :not_ready}

      true ->
        card
        |> body(decision, actor, Map.new(opts))
        |> Client.decide(Keyword.get_lazy(opts, :client, &Poller.client/0))
    end
  end

  defp body(card, decision, actor, opts) do
    ref =
      case {opts, card} do
        {%{card_id: id}, _card} -> %{"card" => id}
        {%{hold: ref}, _card} when is_binary(ref) -> %{"hold" => ref}
        {_opts, %{"client" => "ontic", "hold" => ref}} when is_binary(ref) -> %{"hold" => ref}
        {_opts, card} -> %{"card" => card["id"]}
      end

    name = if decision == :approve, do: confirm(card, opts[:confirm])

    ref
    |> Map.merge(%{
      "decision" => to_string(decision),
      "digest" => card["digest"],
      "actor" => actor
    })
    |> then(fn body -> if name, do: Map.put(body, "confirm", name), else: body end)
  end

  defp blank?(name), do: not is_binary(name) or String.trim(name) == ""
end
