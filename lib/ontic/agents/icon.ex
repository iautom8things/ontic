defmodule Ontic.Agents.Icon do
  @moduledoc """
  An agent's icon pick (ontic.web.shell.req.glyph_pick,
  ontic.web.shell.req.pick_stored): one of twelve silhouettes in one of eight
  hues. `OnticWeb.Glyphs` draws them; this module picks and stores them.

  `pick/2` chooses both from the agent's id and the picks of the live agents:

    1. h is FNV-1a, 32 bit, over the id's bytes. The hashed shape is
       `rem(h, 12)` and the hashed hue is `rem(h >>> 12, 8)`.
    2. The shape walks from the hashed shape in steps of 5 to the first
       shape no live agent holds; the hue walks from the hashed hue in steps
       of 3 to the first free hue.
    3. When only one walk finds a free value, the other keeps its hashed
       value. When neither does, the 96 pairs are probed from the hashed
       start, shape fastest, and the first free pair wins.
    4. With no free pair, the hashed pair comes back with `dup: true`.

  `Ontic.Agents.create/2` stores a chat agent's pick once, against the live
  chat agents of that moment, as `icon_shape` (the shape id, such as
  "cloud") and `icon_hue` (the hue name, such as "teal"). Every icon of the
  agent renders from the stored pair, so it never moves when other agents
  come or go. Templates and system agents take no pick.

  Workers copy their starter’s shape and hue without reserving another pair.

  `mark_for/1` says what any actor's mark draws: a chat agent's or a
  worker's pick, or a neutral tile.
  """
  import Bitwise

  @shape_ids ~w(squircle notch cloud star pentagon clover leaf dome ring twin drop trefoil)
  @hues ~w(Ochre Cyan Olive Teal Rose Navy Violet Steel)
  @shape_count length(@shape_ids)
  @hue_count length(@hues)

  @type pick :: %{
          required(:shape) => 0..11,
          required(:hue) => 0..7,
          required(:dup) => boolean(),
          optional(:inherited?) => boolean()
        }
  @type mark :: pick() | :template | :system | :unknown | :harness

  @doc "The twelve shape ids, in shape order 0 to 11."
  @spec shape_ids() :: [String.t()]
  def shape_ids, do: @shape_ids

  @doc "The hue names, agent-1 to agent-8."
  @spec hue_names() :: [String.t()]
  def hue_names, do: @hues

  @doc "FNV-1a, 32 bit, over the bytes of `id`."
  @spec fnv1a(String.t()) :: non_neg_integer()
  def fnv1a(id) when is_binary(id) do
    for <<byte <- id>>, reduce: 0x811C9DC5 do
      h -> band(bxor(h, byte) * 0x01000193, 0xFFFFFFFF)
    end
  end

  @doc """
  The shape, hue and dup for `id` given the picks of the live agents (maps
  with :shape and :hue). See the moduledoc for the order.
  """
  @spec pick(String.t(), [map()]) :: pick()
  def pick(id, live) do
    h = fnv1a(id)
    shape0 = rem(h, @shape_count)
    hue0 = rem(h >>> 12, @hue_count)

    shapes = MapSet.new(live, & &1.shape)
    hues = MapSet.new(live, & &1.hue)

    shape = walk(shape0, 5, @shape_count, &(&1 not in shapes))
    hue = walk(hue0, 3, @hue_count, &(&1 not in hues))

    cond do
      shape && hue -> %{shape: shape, hue: hue, dup: false}
      shape -> %{shape: shape, hue: hue0, dup: false}
      hue -> %{shape: shape0, hue: hue, dup: false}
      true -> probe(shape0, hue0, MapSet.new(live, &{&1.shape, &1.hue}))
    end
  end

  defp walk(start, step, n, free?) do
    Enum.find_value(0..(n - 1), fn i ->
      value = rem(start + step * i, n)
      if free?.(value), do: value
    end)
  end

  defp probe(shape0, hue0, pairs) do
    Enum.find_value(
      0..(@shape_count * @hue_count - 1),
      %{shape: shape0, hue: hue0, dup: true},
      fn j ->
        shape = rem(shape0 + 5 * rem(j, @shape_count), @shape_count)
        hue = rem(hue0 + 3 * div(j, @shape_count), @hue_count)
        if {shape, hue} not in pairs, do: %{shape: shape, hue: hue, dup: false}
      end
    )
  end

  @doc ~s(The id an agent's icon hashes from. The chief of staff hashes from "chief", the id the rail draws it from.)
  @spec icon_id(String.t()) :: String.t()
  def icon_id("chief-of-staff"), do: "chief"
  def icon_id(slug), do: slug

  @doc """
  The chat agents' picks by agent id. Each agent reads its stored pick; an
  agent stored without one, from before picks were stored, gets the pick
  that walks past the picks of the agents made before it. `agents` come in
  creation order, as `Ontic.Agents.list/0` gives them.
  """
  @spec picks([map()]) :: %{String.t() => pick()}
  def picks(agents) do
    {picks, _live} =
      agents
      |> Enum.filter(&(&1.kind == :chat and &1.slug != "plain"))
      |> Enum.reduce({%{}, []}, fn agent, {picks, live} ->
        pick = stored(agent) || pick(icon_id(agent.slug), live)
        {Map.put(picks, agent.id, pick), [pick | live]}
      end)

    picks
  end

  @doc "The pick a new chat agent gets beside the live chat agents."
  @spec next(String.t(), [map()]) :: pick()
  def next(slug, agents), do: pick(icon_id(slug), Map.values(picks(agents)))

  @doc ~s(A pick as the agents row stores it: %{icon_shape: "cloud", icon_hue: "teal"}.)
  @spec to_fields(pick()) :: %{icon_shape: String.t(), icon_hue: String.t()}
  def to_fields(%{shape: shape, hue: hue}),
    do: %{icon_shape: Enum.at(@shape_ids, shape), icon_hue: String.downcase(Enum.at(@hues, hue))}

  @doc "An agent's or a worker's stored pick, or nil when it has none."
  @spec stored(map()) :: pick() | nil
  def stored(%{icon_shape: shape, icon_hue: hue}) when is_binary(shape) and is_binary(hue) do
    with s when is_integer(s) <- Enum.find_index(@shape_ids, &(&1 == shape)),
         h when is_integer(h) <- Enum.find_index(@hues, &(String.downcase(&1) == hue)) do
      %{shape: s, hue: h, dup: false}
    end
  end

  def stored(_agent), do: nil

  @doc """
  What an actor's mark draws (ontic.web.shell.req.agent_marks): a chat
  agent's stored pick (the pick its id hashes to when the row stores none),
  :harness for the plain chat agent, whose threads wear their harness's mark,
  a worker's inherited pick (:template without a distinct parent mark), :template for a worker template and for a worker session read
  without its row, :system for a system agent, and :unknown for anything
  else. A pick passes through.
  """
  @spec mark_for(term()) :: mark()
  def mark_for(%{shape: shape, hue: hue} = pick) when is_integer(shape) and is_integer(hue),
    do: Map.put_new(pick, :dup, false)

  def mark_for(%{slug: "plain"}), do: :harness

  def mark_for(%{kind: :chat, slug: slug} = agent),
    do: stored(agent) || pick(icon_id(slug), [])

  def mark_for(%{kind: :worker_template}), do: :template
  def mark_for(%{kind: :system}), do: :system
  def mark_for(%Ontic.Sessions.Session{kind: :worker}), do: :template
  # A row of workers or the columns a query took from it.
  def mark_for(%{ticket_ref: _, icon_shape: _} = worker), do: stored(worker) || :template
  def mark_for({:worker, _ref}), do: :template
  def mark_for(_actor), do: :unknown

  @doc "The mark of a worker or a helper, which wears that of the agent that started it."
  @spec inherited(mark()) :: mark()
  def inherited(%{shape: _, hue: _} = pick), do: Map.put(pick, :inherited?, true)
  def inherited(tile), do: tile

  @chief_pick_key {__MODULE__, :chief_pick}

  @doc """
  The chief of staff's mark, cached in `persistent_term` outside database
  transactions so dead renders pay no query. Refreshed on `agents` ledger
  changes (`clear_chief_pick/0`).
  """
  if Mix.env() == :test do
    @spec chief_pick() :: pick()
    def chief_pick, do: read_chief_pick()
  else
    @spec chief_pick() :: pick()
    def chief_pick do
      if Ontic.Repo.in_transaction?() do
        read_chief_pick()
      else
        case :persistent_term.get(@chief_pick_key, :miss) do
          :miss ->
            pick = read_chief_pick()
            :persistent_term.put(@chief_pick_key, pick)
            pick

          pick ->
            pick
        end
      end
    end
  end

  @doc "Clears the cached chief of staff mark when the `agents` table changes."
  @spec clear_chief_pick() :: :ok
  def clear_chief_pick do
    :persistent_term.erase(@chief_pick_key)
    :ok
  end

  defp read_chief_pick do
    mark_for(Ontic.Agents.get("chief-of-staff") || %{kind: :chat, slug: "chief-of-staff"})
  end
end
