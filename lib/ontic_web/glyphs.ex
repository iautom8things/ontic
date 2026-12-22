defmodule OnticWeb.Glyphs do
  @moduledoc """
  Agent icons and kind glyphs, ported from j-ontic's icons.js
  (ontic.web.shell.req.glyph_pick, ontic.web.shell.req.glyph_drawing).

  An agent icon is one of twelve single-outline silhouettes in one of eight
  hues, drawn on a 24 unit grid. `Ontic.Agents.Icon` picks both from the
  agent's id and the picks of the live agents, and `Ontic.Agents.create/2`
  stores the pick, so it never moves when other agents come or go. Icons render from the stored shape and hue with
  `agent_icon/1`: the body fills `--o-agent-N`, the outline strokes
  `--o-agent-edge` and a facet fills `--o-agent-mark`. No silhouette is a
  kind glyph shape; those are drawn by `kind_glyph/1`.
  """
  use Phoenix.Component

  alias Ontic.Agents.Icon

  # Each d is one closed outline (the ring is two, filled evenodd). round:
  # a same-color round-join stroke softens the corners. class: the outline
  # class, round or angular.
  @shapes [
    %{
      id: "squircle",
      name: "Squircle",
      class: "round",
      round?: false,
      d: "M12 2.4c7 0 9.6 2.6 9.6 9.6s-2.6 9.6-9.6 9.6S2.4 19 2.4 12 5 2.4 12 2.4Z"
    },
    %{
      id: "notch",
      name: "Notched circle",
      class: "round",
      round?: false,
      d: "M21.69 9.54A10 10 0 1 1 14.46 2.31A5.5 5.5 0 0 0 21.69 9.54Z"
    },
    %{
      id: "cloud",
      name: "Cloud",
      class: "round",
      round?: false,
      d: "M7.4 19.1A4.4 4.4 0 0 1 7.06 10.31A5.6 5.6 0 0 1 18.2 11.23A4 4 0 0 1 17.2 19.1Z"
    },
    %{
      id: "star",
      name: "Star",
      class: "angular",
      round?: true,
      d:
        "M12.00 3.30L14.70 9.18L21.13 9.93L16.37 14.32L17.64 20.67L12.00 17.50L6.36 20.67L7.63 14.32L2.87 9.93L9.30 9.18Z"
    },
    %{
      id: "pentagon",
      name: "Pentagon",
      class: "angular",
      round?: true,
      d: "M12.00 3.40L20.84 9.83L17.47 20.22L6.53 20.22L3.16 9.83Z"
    },
    %{
      id: "clover",
      name: "Quatrefoil",
      class: "round",
      round?: false,
      d:
        "M7.1 7.1A4.9 4.9 0 0 1 16.9 7.1A4.9 4.9 0 0 1 16.9 16.9A4.9 4.9 0 0 1 7.1 16.9A4.9 4.9 0 0 1 7.1 7.1Z"
    },
    %{
      id: "leaf",
      name: "Leaf",
      class: "angular",
      round?: false,
      d: "M3.6 20.4C3.6 10 10 3.6 20.4 3.6 20.4 14 14 20.4 3.6 20.4Z"
    },
    %{
      id: "dome",
      name: "Dome",
      class: "round",
      round?: true,
      d: "M3.2 17.6C3.2 9.6 7.2 5 12 5s8.8 4.6 8.8 12.6Z"
    },
    %{
      id: "ring",
      name: "Ring",
      class: "round",
      round?: false,
      evenodd?: true,
      facet?: false,
      d:
        "M2.2 12a9.8 9.8 0 1 0 19.6 0a9.8 9.8 0 1 0 -19.6 0ZM7.9 12a4.1 4.1 0 1 0 8.2 0a4.1 4.1 0 1 0 -8.2 0Z"
    },
    %{
      id: "twin",
      name: "Twin",
      class: "round",
      round?: false,
      d: "M12 16.97A6.2 6.2 0 1 1 12 7.03A6.2 6.2 0 1 1 12 16.97Z"
    },
    %{
      id: "drop",
      name: "Drop",
      class: "round",
      round?: false,
      d: "M12 2.4c3.6 4.4 8 8.2 8 12.2a8 8 0 0 1-16 0c0-4 4.4-7.8 8-12.2Z"
    },
    %{
      id: "trefoil",
      name: "Trefoil",
      class: "round",
      round?: false,
      d: "M7.34 9.91A5.2 5.2 0 1 1 16.66 9.91A5.2 5.2 0 1 1 12 18.02A5.2 5.2 0 1 1 7.34 9.91Z"
    }
  ]
  @shapes Enum.map(@shapes, &Map.merge(%{evenodd?: false, facet?: true}, &1))

  if Enum.map(@shapes, & &1.id) != Icon.shape_ids() do
    raise CompileError,
      description: "the drawn silhouettes must follow Ontic.Agents.Icon.shape_ids/0"
  end

  # Kind glyphs on a 16 unit grid (viewBox -1 -1 18 18).
  @kinds %{
    person: %{
      name: "Person",
      shape: "circle",
      token: "kind-person",
      round?: false,
      d: "M2.4 8a5.6 5.6 0 1 0 11.2 0a5.6 5.6 0 1 0 -11.2 0Z"
    },
    decision: %{
      name: "Decision",
      shape: "diamond",
      token: "kind-decision",
      round?: true,
      d: "M8.00 2.40L13.60 8.00L8.00 13.60L2.40 8.00Z"
    },
    ticket: %{
      name: "Ticket",
      shape: "square",
      token: "kind-ticket",
      round?: false,
      d: "M4 3h8a1 1 0 0 1 1 1v8a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1Z"
    },
    artifact: %{
      name: "Artifact",
      shape: "hexagon",
      token: "kind-artifact",
      round?: true,
      d: "M8.00 2.40L12.85 5.20L12.85 10.80L8.00 13.60L3.15 10.80L3.15 5.20Z"
    },
    source: %{
      name: "Source",
      shape: "triangle",
      token: "kind-source",
      round?: true,
      d: "M8.00 2.80L13.40 12.60L2.60 12.60Z"
    },
    note: %{
      name: "Note",
      shape: "capsule",
      token: "kind-note",
      round?: false,
      d: "M5.6 4.6h4.8a3.4 3.4 0 0 1 0 6.8H5.6a3.4 3.4 0 0 1 0-6.8Z"
    },
    project: %{
      name: "Project",
      shape: "target",
      token: nil,
      round?: false,
      d: "M2.6 8a5.4 5.4 0 1 0 10.8 0a5.4 5.4 0 1 0 -10.8 0Z"
    },
    agent: %{
      name: "Agent",
      shape: "agent",
      token: nil,
      round?: false,
      d: "M6 3h4a3 3 0 0 1 3 3v4a3 3 0 0 1-3 3H6a3 3 0 0 1-3-3V6a3 3 0 0 1 3-3Z"
    }
  }
  @kind_order [:person, :decision, :ticket, :artifact, :source, :note]

  @sizes %{
    14 => "size-3.5",
    20 => "size-(--o-av-20)",
    24 => "size-(--o-av-24)",
    32 => "size-(--o-av-32)",
    40 => "size-(--o-av-40)",
    56 => "size-(--o-av-56)"
  }

  @type pick :: Icon.pick()

  @doc "The twelve silhouettes, in shape order 0 to 11."
  @spec shapes() :: [map()]
  def shapes, do: @shapes

  @doc "The hue names, agent-1 to agent-8."
  defdelegate hue_names, to: Icon

  @doc "The six ontology kinds that have a tint, in the Look page's order."
  @spec kinds() :: [atom()]
  def kinds, do: @kind_order

  @doc "A kind's name, shape and tint token."
  @spec kind(atom()) :: map()
  def kind(kind), do: Map.fetch!(@kinds, kind)

  @doc "FNV-1a, 32 bit, over the bytes of `id` (`Ontic.Agents.Icon.fnv1a/1`)."
  defdelegate fnv1a(id), to: Icon

  @doc """
  The shape, hue and dup for `id` given the picks of the live agents
  (`Ontic.Agents.Icon.pick/2`).
  """
  defdelegate pick(id, live), to: Icon

  @doc """
  An agent icon: one svg on a 24 unit viewBox from a stored shape (0 to 11)
  and hue (0 to 7), at 20, 24, 32, 40 or 56 px. It holds no text and no
  literal color.
  """
  attr :shape, :integer, required: true
  attr :hue, :integer, required: true
  attr :size, :integer, default: 24, values: [14, 20, 24, 32, 40, 56]
  attr :class, :any, default: nil
  attr :rest, :global

  def agent_icon(assigns) do
    shape = Enum.at(@shapes, assigns.shape)
    fill = "var(--o-agent-#{assigns.hue + 1})"

    assigns =
      assign(assigns,
        s: shape,
        fill: fill,
        rule: shape.evenodd? && "evenodd",
        size_class: Map.fetch!(@sizes, assigns.size)
      )

    ~H"""
    <svg
      class={["shrink-0 overflow-visible", @size_class, @class]}
      viewBox="0 0 24 24"
      aria-hidden="true"
      data-shape={@s.id}
      data-hue={@hue + 1}
      {@rest}
    >
      <path
        d={@s.d}
        fill-rule={@rule}
        fill="none"
        stroke="var(--o-agent-edge)"
        stroke-width={if(@s.round?, do: "3.8", else: "1.3")}
        stroke-linejoin="round"
      />
      <path
        d={@s.d}
        fill-rule={@rule}
        fill={@fill}
        stroke={@s.round? && @fill}
        stroke-width={@s.round? && "2.6"}
        stroke-linejoin={@s.round? && "round"}
      />
      <path
        :if={@s.facet?}
        d={@s.d}
        fill-rule={@rule}
        transform="translate(12 12) scale(.44) translate(-12 -12)"
        fill="var(--o-agent-mark)"
        stroke={@s.round? && "var(--o-agent-mark)"}
        stroke-width={@s.round? && "2.6"}
        stroke-linejoin={@s.round? && "round"}
      />
    </svg>
    """
  end

  @doc """
  A kind glyph: one shape per ontology kind, tinted with its kind token, with
  marks drawn on top in --o-mark. Marks: :unreviewed (dashed outline),
  :conflict (ring), :gone (broken node with a slash), :replaced (hollow with
  a strike) and :changed (a badge dot).
  """
  attr :kind, :atom, required: true
  attr :marks, :list, default: []
  attr :class, :any, default: "size-3.5"
  attr :rest, :global

  def kind_glyph(assigns) do
    kind = Map.fetch!(@kinds, assigns.kind)
    tint = if kind.token, do: "var(--o-#{kind.token})", else: "var(--o-ink-2)"
    assigns = assign(assigns, k: kind, tint: tint, join: kind.round? && "round")

    ~H"""
    <svg
      class={["inline-block shrink-0 overflow-visible", @class]}
      viewBox="-1 -1 18 18"
      aria-hidden="true"
      data-kind={@kind}
      {@rest}
    >
      <%= cond do %>
        <% @k.shape == "target" -> %>
          <path d={@k.d} fill="none" stroke={@tint} stroke-width="2" />
          <path d="M6.1 8a1.9 1.9 0 1 0 3.8 0a1.9 1.9 0 1 0 -3.8 0Z" fill={@tint} />
        <% :gone in @marks -> %>
          <path
            d={@k.d}
            fill="none"
            stroke={@tint}
            stroke-width="1.5"
            stroke-linejoin={@join}
            stroke-dasharray="3.2 2.2"
          />
          <path d="M3 13L13 3" stroke="var(--o-mark)" stroke-width="1.6" stroke-linecap="round" />
        <% :replaced in @marks -> %>
          <path
            d={@k.d}
            fill="none"
            stroke={@tint}
            stroke-width="1.5"
            stroke-linejoin={@join}
            opacity=".7"
          />
          <path d="M3.2 8h9.6" stroke="var(--o-mark)" stroke-width="1.5" stroke-linecap="round" />
        <% :unreviewed in @marks -> %>
          <path
            d={@k.d}
            fill={@tint}
            fill-opacity=".3"
            stroke={@k.round? && @tint}
            stroke-opacity={@k.round? && ".3"}
            stroke-width={@k.round? && "1.6"}
            stroke-linejoin={@join}
          />
          <path
            d={@k.d}
            fill="none"
            stroke="var(--o-mark)"
            stroke-width="1.4"
            stroke-dasharray="2.1 1.7"
            stroke-linejoin={@join}
          />
        <% true -> %>
          <path
            d={@k.d}
            fill={@tint}
            stroke={@k.round? && @tint}
            stroke-width={@k.round? && "1.6"}
            stroke-linejoin={@join}
          />
      <% end %>
      <circle
        :if={:conflict in @marks}
        cx="8"
        cy="8"
        r="7.7"
        fill="none"
        stroke="var(--o-mark)"
        stroke-width="1.3"
      />
      <circle
        :if={:changed in @marks}
        cx="13.4"
        cy="2.9"
        r="2.7"
        fill="var(--o-mark)"
        stroke="var(--o-canvas)"
        stroke-width="1.2"
      />
    </svg>
    """
  end
end
