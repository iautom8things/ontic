defmodule OnticWeb.MemoryLive.People do
  @moduledoc """
  The People view of /memory, of this machine or of a linked one. A row opens the facts about its
  person.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1]

  attr :people, :list, required: true, doc: "of `OnticWeb.MemoryPeople`, each with its `href`"
  attr :empty, :string, required: true, doc: "what it says without any"
  attr :more?, :boolean, default: false
  attr :more, :string, default: "load-more"
  attr :target, :any, default: nil, doc: "the component that takes `more`, or nil for the page"
  attr :busy?, :boolean, default: false

  def view(assigns) do
    ~H"""
    <.empty_state :if={@people == []} id="memory-people-empty" icon="hero-users">
      {@empty}
    </.empty_state>

    <.row_menus
      :if={@people != []}
      id="memory-people-menus"
      rows="[id^=person-row-]"
      class="flex flex-col divide-y divide-line overflow-hidden rounded-xl border border-line bg-raised shadow-hairline"
    >
      <.link
        :for={entry <- @people}
        id={"person-row-" <> entry.id}
        patch={entry.href}
        class="flex min-h-(--o-row-lg) items-center gap-3 px-4 py-2.5 transition-colors duration-(--o-dur-fast) hover:bg-hover"
      >
        <.who actor={%{kind: :person, name: entry.name}} />
        <span class="min-w-0 flex-1">
          <span class="block truncate text-body-sm font-semibold text-ink">{entry.name}</span>
          <span class="block truncate text-meta text-graphite">
            {entry.project || "Global"}
            <span :if={entry.accounts != []}>
              {" · " <> Enum.join(entry.accounts, ", ")}
            </span>
          </span>
        </span>
        <.domain_tag domain={entry.domain} class="shrink-0 max-desk:hidden" />
        <.badge :if={entry.fact_count > 0} tone={:quiet}>{entry.fact_count}</.badge>
        <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
      </.link>
    </.row_menus>

    <.button
      :if={@more?}
      disabled={@busy?}
      id="memory-people-more"
      intent={:secondary}
      phx-click={@more}
      phx-target={@target}
      class="mt-3"
    >
      Show more
    </.button>
    """
  end
end
