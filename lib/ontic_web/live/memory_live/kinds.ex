defmodule OnticWeb.MemoryLive.Kinds do
  @moduledoc """
  The Schema view of /memory: the kinds and link kinds that wait for the owner, those that stand
  and those declined, of this machine or of a linked one (`OnticWeb.MemoryKinds`).
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.Ontology.LinkKind
  alias OnticWeb.{Glyphs, ObjectComponents}

  @doc "Each button sends `approve-kind`, `reject-kind` and so on, with the `key`."
  attr :schema, :map, required: true
  attr :glyphs, :map, required: true
  attr :target, :any, default: nil, doc: "the component that takes the taps, or nil for the page"
  attr :busy?, :boolean, default: false

  def view(assigns) do
    proposed? = assigns.schema.proposed_kinds != [] or assigns.schema.proposed_links != []
    declined? = assigns.schema.declined_kinds != [] or assigns.schema.declined_links != []
    assigns = assign(assigns, proposed?: proposed?, declined?: declined?)

    ~H"""
    <div id="memory-schema" class="grid gap-5">
      <section
        :if={@proposed?}
        id="schema-proposed"
        aria-labelledby="schema-proposed-h"
        class="rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
      >
        <div class="mb-3 flex items-center gap-2">
          <h2 id="schema-proposed-h" class="text-body font-semibold text-ink">
            Proposed schema changes
          </h2>
          <.badge tone={:turn}>
            {length(@schema.proposed_kinds) + length(@schema.proposed_links)}
          </.badge>
        </div>

        <ul class="divide-y divide-line">
          <li
            :for={kind <- @schema.proposed_kinds}
            id={"proposed-kind-" <> kind.key}
            class="flex flex-wrap items-center gap-3 py-3"
          >
            <span
              class="grid size-7 shrink-0 place-items-center rounded-md bg-well"
              aria-hidden="true"
            >
              <Glyphs.kind_glyph kind={Map.get(@glyphs, kind.key, :note)} class="size-3.5" />
            </span>
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {kind.label} <ObjectComponents.ref_after ref={kind.key} />
              </span>
              <span class="block text-meta text-graphite">
                Kind · {family_label(kind.family)}
              </span>
            </span>
            <.lamp kind="turn" variant={:text}>Needs review</.lamp>
            <div class="flex items-center gap-2">
              <.button
                id={"approve-kind-" <> kind.key}
                intent={:secondary}
                size="sm"
                phx-click="approve-kind"
                phx-target={@target}
                disabled={@busy?}
                phx-value-key={kind.key}
              >
                Approve
              </.button>
              <.button
                id={"reject-kind-" <> kind.key}
                intent={:tertiary}
                size="sm"
                phx-click="reject-kind"
                phx-target={@target}
                disabled={@busy?}
                phx-value-key={kind.key}
              >
                Reject
              </.button>
            </div>
          </li>

          <li
            :for={link <- @schema.proposed_links}
            id={"proposed-link-" <> link.key}
            class="flex flex-wrap items-center gap-3 py-3"
          >
            <span class="min-w-40 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {link.label} <ObjectComponents.ref_after ref={link.key} />
              </span>
              <span class="block text-meta text-graphite">
                Link kind · {link_summary(link)}
              </span>
            </span>
            <.lamp kind="turn" variant={:text}>Needs review</.lamp>
            <div class="flex items-center gap-2">
              <.button
                id={"approve-link-kind-" <> link.key}
                intent={:secondary}
                size="sm"
                phx-click="approve-link-kind"
                phx-target={@target}
                disabled={@busy?}
                phx-value-key={link.key}
              >
                Approve
              </.button>
              <.button
                id={"reject-link-kind-" <> link.key}
                intent={:tertiary}
                size="sm"
                phx-click="reject-link-kind"
                phx-target={@target}
                disabled={@busy?}
                phx-value-key={link.key}
              >
                Reject
              </.button>
            </div>
          </li>
        </ul>
      </section>

      <section
        id="schema-kinds"
        aria-labelledby="schema-kinds-h"
        class="rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
      >
        <div class="mb-3 flex items-center gap-2">
          <h2 id="schema-kinds-h" class="text-body font-semibold text-ink">Approved kinds</h2>
          <.badge tone={:quiet}>{length(@schema.approved_kinds)}</.badge>
        </div>
        <ul class="divide-y divide-line">
          <li
            :for={kind <- @schema.approved_kinds}
            id={"approved-kind-" <> kind.key}
            class="flex items-center gap-3 py-2.5"
          >
            <span
              class="grid size-7 shrink-0 place-items-center rounded-md bg-well"
              aria-hidden="true"
            >
              <Glyphs.kind_glyph kind={Map.get(@glyphs, kind.key, :note)} class="size-3.5" />
            </span>
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {kind.label} <ObjectComponents.ref_after ref={kind.key} />
              </span>
              <span class="block text-meta text-graphite">{family_label(kind.family)}</span>
            </span>
            <.badge :if={Map.get(@schema.node_counts, kind.key, 0) > 0} tone={:quiet}>
              {Map.get(@schema.node_counts, kind.key, 0)}
            </.badge>
          </li>
        </ul>
      </section>

      <section
        id="schema-link-kinds"
        aria-labelledby="schema-link-kinds-h"
        class="rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
      >
        <div class="mb-3 flex items-center gap-2">
          <h2 id="schema-link-kinds-h" class="text-body font-semibold text-ink">
            Approved link kinds
          </h2>
          <.badge tone={:quiet}>{length(@schema.approved_links)}</.badge>
        </div>
        <ul class="divide-y divide-line">
          <li
            :for={link <- @schema.approved_links}
            id={"approved-link-" <> link.key}
            class="flex items-center gap-3 py-2.5"
          >
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {link.label} <ObjectComponents.ref_after ref={link.key} />
              </span>
              <span class="block text-meta text-graphite">{link_summary(link)}</span>
            </span>
            <.badge :if={Map.get(@schema.fact_counts, link.key, 0) > 0} tone={:quiet}>
              {Map.get(@schema.fact_counts, link.key, 0)}
            </.badge>
          </li>
        </ul>
      </section>

      <details
        :if={@declined?}
        id="schema-declined"
        class="rounded-xl border border-line bg-raised px-5 py-3 shadow-hairline"
      >
        <summary class="cursor-pointer py-1 text-meta font-semibold text-ink-2">
          Declined proposals ({length(@schema.declined_kinds) + length(@schema.declined_links)})
        </summary>
        <ul class="mt-2 divide-y divide-line">
          <li
            :for={kind <- @schema.declined_kinds}
            id={"declined-kind-" <> kind.key}
            class="flex items-center gap-3 py-2"
          >
            <span class="min-w-0 flex-1 text-body-sm text-ink-2">
              {kind.label} <ObjectComponents.ref_after ref={kind.key} />
            </span>
            <.button
              id={"approve-declined-kind-" <> kind.key}
              intent={:tertiary}
              size="sm"
              phx-click="approve-kind"
              phx-target={@target}
              disabled={@busy?}
              phx-value-key={kind.key}
            >
              Approve
            </.button>
          </li>
          <li
            :for={link <- @schema.declined_links}
            id={"declined-link-" <> link.key}
            class="flex items-center gap-3 py-2"
          >
            <span class="min-w-0 flex-1 text-body-sm text-ink-2">
              {link.label} <ObjectComponents.ref_after ref={link.key} />
            </span>
            <.button
              id={"approve-declined-link-" <> link.key}
              intent={:tertiary}
              size="sm"
              phx-click="approve-link-kind"
              phx-target={@target}
              disabled={@busy?}
              phx-value-key={link.key}
            >
              Approve
            </.button>
          </li>
        </ul>
      </details>
    </div>
    """
  end

  defp family_label(family),
    do: family |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp link_summary(%LinkKind{object: object, cardinality: cardinality}) do
    target = if object == :node, do: "links items", else: "plain value"
    card = if cardinality == :one, do: "single value", else: "multiple values"
    "#{target}, #{card}"
  end
end
