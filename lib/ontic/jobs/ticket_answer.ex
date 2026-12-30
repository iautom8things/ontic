defmodule Ontic.Jobs.TicketAnswer do
  @moduledoc """
  Tells a bw ticket that the owner answered or dismissed the decision about it, and takes
  their label off it (ontic.attention.card_with_ticket).

  It reads the ticket before each try, so a try after a failure adds no second comment. The
  label stays while another card asks about the ticket, and when somebody set it again after
  the answer, since that is a new request. The card is decided already, so a failure here
  brings nothing back.

  Who can read the board (`Ontic.Bw.Audience`) decides what the comment holds. Only the owner:
  the option and their own words. Colleagues in a private repo: the option alone, since the
  words were for the agent. Everybody, or nobody can tell: only that there is an answer, and
  which card has it.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 20,
    unique: [period: :infinity, keys: [:hold_id]]

  alias Ontic.Attention
  alias Ontic.{Bw, Holds, Secrets}
  alias Ontic.Bw.Audience
  alias Ontic.Holds.{Hold, Tickets, Words}

  @longest 900

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(10 * 2 ** (attempt - 1), @longest)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"hold_id" => id} = args}) do
    with %Hold{status: status} = hold when status in [:approved, :denied] <- Holds.get(id),
         %{"id" => ticket, "board" => board} <- Tickets.of(hold),
         {:ok, raw} <- Bw.show(:owner, board, ticket, links: false),
         :ok <- comment(hold, board, raw, args["note"]) do
      unlabel(hold, board, raw)
    else
      {:error, _reason} = error -> error
      _no_ticket -> :ok
    end
  end

  defp comment(hold, board, %{"id" => id} = raw, note) do
    texts = texts(hold, note)
    written = for %{"text" => text} <- List.wrap(raw["comments"]), do: String.trim(text)

    if Enum.any?(Map.values(texts), &(&1 in written)) do
      :ok
    else
      with {:ok, _ticket} <- Bw.comment(:owner, board, id, texts[Audience.of(board)]), do: :ok
    end
  end

  # What the ticket says to each audience.
  defp texts(hold, note) do
    {choice, words} = answer(hold, note)
    short = "#{said(hold)} the question #{hold.ref} in Ontic."

    %{
      owner: text(hold, [choice, words]) || short,
      colleagues: text(hold, [if(!own_words?(hold), do: choice)]) || short,
      anyone: short
    }
  end

  defp said(%Hold{status: :approved}), do: "Answered"
  defp said(%Hold{status: :denied}), do: "Dismissed"

  defp answer(%Hold{status: :approved, payload: %{"decision" => decision}}, _note),
    do: {decision["choice"], Words.said(decision["note"])}

  defp answer(_dismissed, note), do: {nil, Words.said(note)}

  # An answer that was none of the options is the owner's own words.
  defp own_words?(%Hold{payload: payload}), do: get_in(payload, ["decision", "own"]) == true

  # Nil when nothing is left to say, or when a secret or a screen that could not run keeps
  # it off the ticket.
  defp text(hold, parts) do
    parts = Enum.reject(parts, &is_nil/1)
    text = String.trim("#{said(hold)} (#{hold.ref}): #{Enum.join(parts, "\n\n")}")
    if parts != [] and Secrets.screen(text) == :clean, do: text
  end

  defp unlabel(hold, board, %{"id" => id} = raw) do
    flags = Enum.filter(List.wrap(raw["labels"]), &(&1 in Attention.Bw.labels()))

    if flags == [] or Tickets.asked_elsewhere?(hold) do
      :ok
    else
      with {:ok, at} <- Attention.Bw.labeled_at(board, raw) do
        if at && DateTime.after?(at, hold.updated_at),
          do: :ok,
          else: with({:ok, _ticket} <- Bw.label(:owner, board, id, [], flags), do: :ok)
      end
    end
  end
end
