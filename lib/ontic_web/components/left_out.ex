defmodule OnticWeb.LeftOut do
  @moduledoc """
  What a linked machine has and this one does not list, in a line below the list that lacks it. A
  busy machine on an Ontic from before `Ontic.Fleet.SnapshotRest` cuts its lists, and so does any
  machine while a page of the rest does not arrive.
  """
  use OnticWeb, :html

  alias Ontic.Fleet.Remote

  @words %{
    "agents" => {"thread", "threads"},
    "workers" => {"worker", "workers"},
    "flows" => {"flow", "flows"},
    "pr_watches" => {"pull request", "pull requests"}
  }

  attr :id, :string, required: true
  attr :left_out, :list, required: true, doc: "What `Ontic.Fleet.Remote.left_out/1` answers."

  attr :lists, :list,
    required: true,
    doc: "The lists the page shows, of agents, workers, flows and pr_watches."

  attr :instance, :string, default: nil, doc: "The one machine the list is for, nil for all."
  attr :class, :any, default: nil

  def left_out(assigns) do
    lines =
      for %{instance: name} = one <- assigns.left_out,
          assigns.instance in [nil, name],
          counts = for(list <- assigns.lists, n = one.counts[list], do: {n, list}),
          counts != [],
          do: %{name: name, text: text(counts, one)}

    assigns = assign(assigns, lines: lines)

    ~H"""
    <p
      :for={line <- @lines}
      id={@id <> "-" <> line.name}
      class={["flex flex-wrap items-center gap-x-3 gap-y-1 text-meta text-graphite", @class]}
    >
      {line.text}
      <.button
        id={@id <> "-" <> line.name <> "-open"}
        navigate={Remote.thread_path(line.name)}
        intent={:tertiary}
        size="sm"
      >
        Open {line.name} <.icon name="hero-chevron-right-mini" class="size-4" />
      </.button>
    </p>
    """
  end

  defp text(counts, %{instance: name, outdated?: outdated?}) do
    more =
      Enum.map_join(counts, " and ", fn {n, list} -> "#{n} more #{word(n, @words[list])}" end)

    verb = if match?([{1, _list}], counts), do: "isn't", else: "aren't"
    said = "#{more} on #{name} #{verb} shown here."

    if outdated?, do: said <> " It needs a newer Ontic. Update it there.", else: said
  end

  defp word(1, {one, _many}), do: one
  defp word(_n, {_one, many}), do: many
end
