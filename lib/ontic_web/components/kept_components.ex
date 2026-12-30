defmodule OnticWeb.KeptComponents do
  @moduledoc """
  What a machine keeps on its disk (ontic.platform.kept_on_disk), in Settings for this one and in its
  sheet on Machines for a linked one. A size that is not known says so.
  """
  use OnticWeb, :html

  alias Ontic.Stamp

  attr :id, :string, required: true
  attr :kept, :map, required: true, doc: "from `Ontic.Ops.Kept`"
  attr :findings, :list, default: [], doc: "from `Ontic.HostCatalog.Transcripts`"

  @doc "One row for each thing that is kept, its size on the right. A tap says more of it."
  def kept(assigns) do
    ~H"""
    <div
      id={@id}
      class="grid grid-cols-1 divide-y divide-line overflow-hidden rounded-xl border border-line bg-raised"
    >
      <.row
        id={@id <> "-database"}
        name="Database"
        line="Threads, facts and settings"
        size={@kept.database}
      >
        <p>Search is part of it.</p>
        <p>
          Questions you asked on a card, and their answers, are deleted 30 days after you asked, once the card no longer waits.
        </p>
      </.row>
      <.row
        id={@id <> "-transcripts"}
        name="Transcripts"
        line={oldest(@kept)}
        size={@kept.transcripts}
      >
        <p>{conversations(@kept)}</p>
        <OnticWeb.InstancesComponents.transcripts
          :if={@findings != []}
          findings={@findings}
          id={@id <> "-delete"}
        />
      </.row>
      <.row
        id={@id <> "-backups"}
        name="Backups"
        line={newest(@kept)}
        size={@kept.backups}
      >
        <p>{nights(@kept)}</p>
      </.row>
    </div>
    """
  end

  defp oldest(%{oldest: %DateTime{} = at}),
    do: "The oldest is from " <> (at |> Stamp.local_date() |> Stamp.date())

  defp oldest(%{transcripts: nil}), do: "Could not be read"
  defp oldest(_none), do: "None yet"

  defp newest(%{newest_backup: %DateTime{} = at}), do: "Newest from " <> Stamp.stamp(at)
  defp newest(%{backups: nil}), do: "Could not be read"
  defp newest(_none), do: "No nightly backup yet"

  defp conversations(%{conversations: 1}),
    do: "1 conversation, in a file of the program its agent ran in."

  defp conversations(%{conversations: n}) when is_integer(n),
    do: "#{n} conversations, each in a file of the program its agent ran in."

  defp conversations(_unknown), do: "Each is a file of the program its agent ran in."

  defp nights(%{keep: keep, nights: nights}) when is_integer(keep) and is_integer(nights) do
    "One copy of the database each night. Ontic keeps the newest #{keep}. " <>
      "There #{if nights == 1, do: "is", else: "are"} #{nights} now."
  end

  defp nights(_unknown), do: "One copy of the database each night."

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :line, :string, required: true
  attr :size, :integer, required: true
  slot :inner_block, required: true

  defp row(assigns) do
    ~H"""
    <div>
      <.disclosure_button
        id={@id <> "-toggle"}
        controls={@id}
        display="grid"
        class="group h-auto! min-h-(--o-row) w-full justify-start gap-3 rounded-none! px-4 py-2.5 text-left hover:bg-hover"
      >
        <span class="grid min-w-0 flex-1 gap-0.5">
          <span class="text-body-sm font-semibold text-ink">{@name}</span>
          <span class="text-meta font-regular whitespace-normal text-graphite">{@line}</span>
        </span>
        <span data-size class="shrink-0 text-body-sm font-regular text-ink tabular-nums">
          {if @size, do: size_label(@size), else: "Not known"}
        </span>
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-aria-expanded:rotate-90"
        />
      </.disclosure_button>
      <div id={@id} class="hidden grid-cols-1 gap-2 px-4 pb-3 text-body-sm text-ink-2">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end
end
