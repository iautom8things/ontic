defmodule OnticWeb.CardLinks do
  @moduledoc """
  The decision cards that agent prose names by their ref, such as h-157
  (ontic.web.threads.req.card_links). `find/1` answers from the holds of this machine. A ref of
  anything else, such as a draft or a gated call, stays as it was written.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Holds.Hold
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias OnticWeb.PullLinks

  # With the edges of a ticket id, so a part of a longer word or an address is none.
  @ref ~r"(?<![\w./@:&#-])[h]-[1-9]\d{0,6}(?![\w/-]|\.\w)"

  # An answer in words of their own can be a paragraph.
  @most_said 40

  @type key :: String.t()
  @type card :: %{
          kind: :card,
          name: String.t(),
          title: String.t(),
          href: String.t(),
          scope: atom() | {atom(), String.t() | nil},
          state: String.t()
        }

  @doc "The refs in a text, as {start, length, key}."
  @spec scan(String.t()) :: [{non_neg_integer(), pos_integer(), key()}]
  def scan(text) do
    if String.contains?(text, "h-"),
      do:
        for(
          [{at, size}] <- Regex.scan(@ref, text, return: :index),
          do: {at, size, binary_part(text, at, size)}
        ),
      else: []
  end

  @doc "Every ref that `text` may name."
  @spec keys(String.t()) :: [key()]
  def keys(text), do: Enum.uniq(for {_at, _size, key} <- scan(text), do: key)

  @doc "The decision card of each of `keys`, nil for a ref that names none."
  @spec find([key()]) :: %{key() => card() | nil}
  def find([]), do: %{}

  def find(keys) do
    cards =
      from(h in Hold,
        left_join: s in Session,
        on: s.id == h.session_id,
        left_join: p in Project,
        on: p.id == coalesce(h.project_id, s.project_id),
        where: h.ref in ^keys and h.kind == :decision_ask,
        select: {h, p, s.domain}
      )
      |> Repo.all()
      |> Map.new(fn {hold, project, domain} -> {hold.ref, card(hold, project, domain)} end)

    Map.new(keys, &{&1, cards[&1]})
  end

  defp card(hold, project, domain) do
    title = hold.payload["topic"] || hold.target || hold.ref

    %{
      kind: :card,
      name: PullLinks.cut(title),
      title: title,
      href: "/?" <> URI.encode_query(item: hold.ref),
      scope: if(project, do: {project.domain, project.space_id}, else: domain),
      state: state(hold)
    }
  end

  defp state(%Hold{status: :approved, payload: %{"decision" => %{"choice" => "" <> said}}}),
    do: said(said)

  defp state(%Hold{status: :approved}), do: "answered"
  defp state(%Hold{status: :denied}), do: "dismissed"
  defp state(%Hold{status: :withdrawn}), do: "withdrawn"

  # An answer that can still be taken back.
  defp state(%Hold{answer_at: %DateTime{}, answer: %{"choice" => "" <> said}}), do: said(said)
  defp state(_waiting), do: "waits for you"

  defp said(words),
    do: words |> String.replace(~r/\s+/u, " ") |> String.trim() |> PullLinks.cut(@most_said)

  @doc """
  What stands in gray after the title of `card`, such as "h-157, Yes". This is the one place
  that says it: with nil for all, only the title stays.
  """
  @spec says(card(), key()) :: String.t() | nil
  def says(card, ref), do: ref <> ", " <> card.state
end
