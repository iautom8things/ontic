defmodule OnticWeb.ProjectLive.Timeline do
  @moduledoc """
  The entries of a project's Timeline as the page draws them, for a project here
  (ontic.web.project.req.timeline) and one on a linked machine
  (ontic.web.project.req.linked_timeline).
  """
  use OnticWeb, :html

  alias Ontic.Stamp
  alias OnticWeb.{FactComponents, Glyphs}
  alias OnticWeb.ProjectLive.Facts

  @doc "One entry of `Ontic.Ontology.Timeline` with its id on the page and its sentence."
  @spec row(map(), map()) :: map()
  def row(%{fact: fact} = entry, labels) do
    statement =
      fact
      |> Map.merge(%{
        subject_name: fact.subject.name,
        object_name: fact.object_node && fact.object_node.name
      })
      |> Facts.row_statement(labels)

    entry
    |> Map.take([:kind, :at, :action, :actor, :actor_name])
    |> Map.merge(%{
      id: id(entry),
      ref: fact.ref,
      statement: statement,
      marks: FactComponents.marks(fact)
    })
  end

  def row(entry, _labels), do: Map.put(entry, :id, id(entry))

  defp id(%{kind: :month, at: date}), do: "tl-m-#{date.year}-#{date.month}"
  defp id(%{kind: :visit}), do: "tl-visit"

  defp id(%{kind: kind, change_id: change_id, fact: fact}) do
    prefix = if kind == :decision, do: "tl-d", else: "tl-c"
    "#{prefix}-#{change_id}-#{fact.ref}"
  end

  attr :entries, :any, required: true, doc: "a stream, or a list of {id, entry}"
  attr :empty, :boolean, required: true
  attr :more, :boolean, required: true

  attr :base, :string,
    default: nil,
    doc:
      "the project's page, where an entry opens its fact. Without it one opens in Memory when `here` is its ref on this machine."

  attr :there, :any,
    default: nil,
    doc: "the page that opens a ref of the linked machine, for an entry that is only there"

  def list(assigns) do
    ~H"""
    <.empty_state :if={@empty} id="timeline-empty" icon={Ontic.Icons.of(:time, :outline)}>
      No decisions or fact changes yet.
    </.empty_state>
    <%!-- The timeline reads as a transcript; facts and sources have their own menus. --%>
    <ol
      id="timeline"
      phx-update={is_struct(@entries) && "stream"}
      data-no-menu
      aria-labelledby="tab-timeline"
    >
      <li :for={{id, entry} <- @entries} id={id} data-entry={entry.kind}>
        <%= case entry.kind do %>
          <% :month -> %>
            <h2 class="mt-4 mb-1 px-2 text-meta font-semibold text-graphite">
              {Calendar.strftime(entry.at, "%B %Y")}
            </h2>
          <% :visit -> %>
            <p
              id="timeline-visit"
              class="my-2 flex items-center gap-2 border-y border-line py-2 text-meta text-graphite"
            >
              <.icon name={Ontic.Icons.of(:time, :mini)} class="size-4 text-icon" /> You were here
            </p>
          <% _change when @base != nil -> %>
            <.link
              patch={@base <> "?" <> URI.encode_query(tab: "timeline", fact: entry.ref)}
              data-fact-ref={entry.ref}
              aria-current={entry.open && "true"}
              class={[current_bar(:row), line(), "hover:bg-hover"]}
            >
              <.change entry={entry} />
            </.link>
          <% _change -> %>
            <.link
              :if={entry.here}
              navigate={~p"/memory?#{%{"fact" => entry.here}}"}
              class={[line(), "hover:bg-hover"]}
            >
              <.change entry={entry} />
            </.link>
            <.link
              :if={!entry.here}
              patch={@there.(entry.ref)}
              data-fact-ref={entry.ref}
              class={[line(), "hover:bg-hover"]}
            >
              <.change entry={entry} />
            </.link>
        <% end %>
      </li>
    </ol>
    <.button :if={@more} id="timeline-earlier" intent={:tertiary} phx-click="timeline-earlier">
      Show earlier
    </.button>
    """
  end

  defp line,
    do: "flex min-h-(--o-hit) items-center gap-2 rounded-md px-2 py-2 text-body-sm text-ink"

  attr :entry, :map, required: true

  defp change(assigns) do
    ~H"""
    <Glyphs.kind_glyph
      kind={if(@entry.kind == :decision, do: :decision, else: :note)}
      marks={@entry.marks}
      class="size-4"
    />
    <span class="min-w-0 flex-1 wrap-break-word">
      <span :if={@entry.action} class="mb-1 block text-caption text-graphite">
        <.who actor={@entry.actor}>
          {@entry.actor_name} {verb(@entry.action)}
        </.who>
      </span>
      {@entry.statement}
    </span>
    <time datetime={DateTime.to_iso8601(@entry.at)} class="shrink-0 text-caption text-graphite">
      {Stamp.stamp(@entry.at)}
    </time>
    """
  end

  defp verb(:confirmed), do: "confirmed"
  defp verb(:undid), do: "undid a change"
end
