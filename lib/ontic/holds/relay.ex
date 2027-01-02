defmodule Ontic.Holds.Relay do
  @moduledoc """
  Relays ask and tool holds to mcpd as `relay.ask` cards, so the owner can
  answer them from mcpd's inbox or the Slack DM while they are away from the
  page (ontic.outbox.relay_timing, ontic.outbox.relay_decides_hold).

  A pending ask or tool hold with no card yet is due once it has waited 2
  minutes while an authenticated page is connected, or at once when none
  is. Draft and field_change holds never are. Each hold gets one relay card:
  one that expired leaves the hold pending and answerable on the page, with
  no second card. `Ontic.Holds.Sender` submits due holds with drafts,
  oldest first, within the 4-card limit, and turns the card's answer into
  the page's answer with `decided_via` set to where they answered. When they
  answer on the page first, the Sender ends the relay card at the next
  poll.

  The check takes `now` as an argument, so tests run it at any time.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Holds
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias Ontic.Repo

  @wait 120
  @max_title 200

  @doc "How long an ask or tool hold waits on a connected page before it is relayed: 2 minutes."
  @spec wait_seconds() :: pos_integer()
  def wait_seconds, do: @wait

  @doc """
  The holds due a relay card at `now`, oldest first. `connected?` says
  whether an authenticated page is connected (`Ontic.Presence`).
  """
  @spec due(DateTime.t(), boolean()) :: [Hold.t()]
  def due(%DateTime{} = now, connected?) do
    cutoff = if connected?, do: DateTime.add(now, -@wait, :second), else: now

    Repo.all(
      from h in Hold,
        where:
          h.kind in [:ask, :tool] and h.status == :pending and h.card_state == :none and
            h.inserted_at <= ^cutoff,
        where: ^Hold.asking(now),
        order_by: [asc: h.inserted_at, asc: h.n]
    )
  end

  @doc """
  Runs the relay check at `now`: the Sender's queue run, which submits due
  relay cards with waiting drafts, oldest first. Options as
  `Ontic.Holds.Sender.run/2`.
  """
  @spec check(DateTime.t(), keyword()) :: {:ok, [Hold.t()]} | {:error, :not_ready}
  def check(%DateTime{} = now, opts \\ []), do: Sender.run(now, opts)

  @doc """
  The mount, tool and arguments of a hold's relay card: the agent and the
  tool in the title, then the input summary, whether a part of it is hidden,
  why it waits and the hold's link in Ontic.
  """
  @spec mcpd_call(Hold.t()) :: {String.t(), String.t(), map()}
  def mcpd_call(%Hold{kind: kind} = hold) when kind in [:ask, :tool] do
    title = clip("#{Draft.agent_name(hold)} asks to run #{hold.tool}")

    why =
      case hold do
        %Hold{kind: :tool, class: class} when not is_nil(class) ->
          "Ontic held it as #{Holds.class_label(class)}."

        _ask ->
          "It asks before it runs."
      end

    question =
      [
        hold.target || hold.tool,
        Holds.hidden_part(hold),
        why,
        "In Ontic: #{Draft.item_url(hold.ref)}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n\n")

    {"relay", "ask", %{"hold" => hold.ref, "title" => title, "question" => question}}
  end

  defp clip(title) do
    title = String.replace(title, ~r/[\r\n]+/, " ")

    if byte_size(title) <= @max_title do
      title
    else
      title
      |> String.graphemes()
      |> Enum.reduce_while("", fn g, acc ->
        if byte_size(acc <> g) <= @max_title - 3, do: {:cont, acc <> g}, else: {:halt, acc}
      end)
      |> Kernel.<>("…")
    end
  end
end
