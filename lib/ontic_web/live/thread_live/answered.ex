defmodule OnticWeb.ThreadLive.Answered do
  @moduledoc """
  What the agents of a thread asked the owner that is answered or over, for the Decisions tab
  (ontic.web.threads.req.panel_decisions): questions, decisions, drafts and proposed routines, a
  page at a time and the newest first. Whether a tool may run is not among them. That stands in
  the workbench.

  A thread on another machine is read there, and that machine says what a link may see.
  """
  alias Ontic.Attention.Row
  alias Ontic.Fleet.{Protocol, Remote, Store}
  alias Ontic.Holds.Hold
  alias OnticWeb.{ObjectComponents, ThreadLive}
  alias OnticWeb.ThreadLive.{RemoteHolds, Thread}

  @kinds [:question, :decision_ask, :draft, :routine_proposal]
  @page 30

  @typedoc "Some briefs (`ObjectComponents.brief/1`), and where the next page starts, if there is one."
  @type page :: %{briefs: [map()], next: pos_integer() | nil}

  @doc "Whether a brief of the workbench is one of a thread's decisions."
  @spec decision?(map()) :: boolean()
  def decision?(%{entry: %{hold: %Hold{kind: kind}}}), do: kind in @kinds
  def decision?(%{row: %Row{data: %{hold: %Hold{kind: kind}}}}), do: kind in @kinds
  def decision?(%{row: %Row{data: %{signoff: %{}}}}), do: true
  def decision?(_shown), do: false

  @doc """
  A page of `place`, a thread here or `{machine, slug}`, below the number `before`. `:older` is a
  machine whose Ontic has no such page yet.
  """
  @spec read(Thread.t() | {String.t(), String.t()}, pos_integer() | nil) ::
          {:ok, page()} | {:error, :older | term()}
  def read({machine, slug}, before) do
    if Protocol.knows?(Store.get(machine), :answered_cards) do
      with {:ok, %{"entries" => entries} = json} <- Remote.get_answered(machine, slug, before) do
        briefs =
          for entry <- entries, %{row: row} <- [RemoteHolds.decode(entry, machine)] do
            ObjectComponents.brief(row)
          end

        {:ok, %{briefs: briefs, next: json["next"]}}
      end
    else
      {:error, :older}
    end
  end

  def read(%Thread{} = thread, before) do
    {holds, next} = fill(thread, before, & &1)
    entries = holds |> ThreadLive.prepare_hold_entries(thread) |> Map.values()
    entries = Map.new(entries, &{&1.hold.id, &1})
    who = ObjectComponents.who_name(thread)

    briefs =
      for hold <- holds,
          do: entries[hold.id] |> Map.put_new(:who, who) |> ObjectComponents.brief()

    {:ok, %{briefs: briefs, next: next}}
  end

  @doc "The page for a linked machine. `cards` makes the cards of those holds that its link may see."
  @spec to_json(Thread.t(), pos_integer() | nil, ([Hold.t()] -> [map()])) :: map()
  def to_json(thread, before, cards) do
    {cards, next} = fill(thread, before, cards)
    %{"entries" => cards, "next" => next}
  end

  # What is left out of a page makes room for older ones, so none comes back short.
  defp fill(thread, before, pick, found \\ []) do
    {page, more} = thread |> Thread.settled(@kinds, before, @page + 1) |> Enum.split(@page)
    found = found ++ pick.(page)
    next = if more != [], do: List.last(page).n

    if next && length(found) < @page, do: fill(thread, next, pick, found), else: {found, next}
  end
end
