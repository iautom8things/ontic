defmodule OnticWeb.AgentLive.Sent do
  @moduledoc """
  What Ontic sent an agent's last session at its start, part by part, and what
  changed since the session before (ontic.agents.sent_layers).
  """
  use OnticWeb, :html

  import OnticWeb.AgentComponents, only: [card: 1]
  import OnticWeb.SessionComponents, only: [token_count: 1]

  alias Ontic.Evals.Layers
  alias Ontic.Evals.Layers.Sent
  alias OnticWeb.AgentLive.Diff

  @labels %{
    agent: "Instructions",
    writing_rule: "Writing rule",
    house_lines: "Ontic's own lines",
    tools: "Ontic's tools",
    context: "Context"
  }

  @doc "The parts of an agent's last start, nil when none is saved."
  @spec load(String.t()) :: map() | nil
  def load(agent_id) do
    case Sent.starts(agent_id, 2) do
      [] -> nil
      [last] -> sent(last, nil)
      [last, before] -> sent(last, before)
    end
  end

  defp sent(last, before) do
    parts =
      for name <- last.layers |> Enum.map(& &1.name) |> Enum.uniq() do
        layers = Enum.filter(last.layers, &(&1.name == name))

        %{
          name: name,
          tokens: layers |> Enum.map(& &1.bytes) |> Enum.sum() |> Layers.tokens(),
          lines: lines(last.layers, name),
          diff: before && diff(before.layers, last.layers, name)
        }
      end

    %{
      at: last.session.started_at,
      parts: parts,
      tokens: parts |> Enum.map(& &1.tokens) |> Enum.sum()
    }
  end

  # A context differs every time and its words are not saved, so it has no diff.
  defp diff(_before, _now, :context), do: nil

  defp diff(before, now, name) do
    case {Layers.text(before, name), Layers.text(now, name)} do
      {nil, _now} -> nil
      {same, same} -> nil
      _changed -> Diff.lines_diff(lines(before, name), lines(now, name))
    end
  end

  defp lines(_layers, :context), do: []

  # A tool reads as its name and what it says it does.
  defp lines(layers, :tools) do
    for %{"name" => name} = tool <- layers |> Layers.text(:tools) |> Jason.decode!(),
        do: "#{name}: #{tool["description"]}"
  end

  defp lines(layers, name),
    do: layers |> Layers.text(name) |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))

  attr :sent, :map, required: true

  def sent_card(assigns) do
    ~H"""
    <.card id="sent" title="Sent to its last session">
      <:aside>
        <time class="text-meta text-graphite tabular-nums" datetime={DateTime.to_iso8601(@sent.at)}>
          {Ontic.Stamp.stamp(@sent.at)}
        </time>
      </:aside>
      <ul>
        <li :for={part <- @sent.parts} class="border-t border-line first:border-t-0">
          <.part part={part} />
        </li>
      </ul>
      <p class="flex justify-between gap-3 border-t border-line pt-2.5 text-body-sm font-semibold">
        <span>Together</span>
        <span class="tabular-nums">About {token_count(@sent.tokens)} tokens</span>
      </p>
      <:note>
        This is what Ontic sent. The program adds its own prompt, files such as AGENTS.md, and skills. Ontic cannot see those.
      </:note>
    </.card>
    """
  end

  attr :part, :map, required: true

  defp part(%{part: %{name: :context}} = assigns) do
    ~H"""
    <div id="sent-context" class="flex min-h-(--o-hit) items-center gap-2 py-2 pl-5.5 text-body-sm">
      <span class="min-w-0 flex-1">
        Context
        <span class="text-meta text-graphite max-desk:block">Its words stay in the session</span>
      </span>
      <.size tokens={@part.tokens} />
    </div>
    """
  end

  defp part(assigns) do
    assigns = assign(assigns, label: @labels[assigns.part.name])

    ~H"""
    <details
      id={"sent-#{@part.name}"}
      phx-mounted={JS.ignore_attributes("open")}
      class="group/sent text-body-sm"
    >
      <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 py-2 [&::-webkit-details-marker]:hidden">
        <.icon
          name="hero-chevron-right-mini"
          class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-quick) group-open/sent:rotate-90"
        />
        <span class="min-w-0 flex-1">
          {@label}
          <span :if={@part.diff} class="text-meta text-graphite max-desk:block">
            Changed since the one before
          </span>
        </span>
        <.size tokens={@part.tokens} />
      </summary>
      <ul
        :if={@part.diff}
        id={"sent-#{@part.name}-diff"}
        class="mb-2 grid max-h-96 gap-0.5 overflow-auto rounded-sm bg-well px-3 py-2 font-mono text-caption leading-caption wrap-anywhere"
      >
        <Diff.diff_line :for={line <- @part.diff} line={line} />
        <li :if={@part.diff == []} class="font-sans">
          Only the order, blank lines or a tool's inputs changed.
        </li>
      </ul>
      <ul class="mb-3 grid max-h-96 gap-1.5 overflow-auto rounded-sm bg-well px-3 py-2 text-meta text-ink-2 wrap-anywhere">
        <li :for={line <- @part.lines} class="whitespace-pre-wrap">{line}</li>
      </ul>
    </details>
    """
  end

  attr :tokens, :integer, required: true

  defp size(assigns) do
    ~H"""
    <span class="shrink-0 text-meta text-graphite tabular-nums">
      About {token_count(@tokens)} tokens
    </span>
    """
  end
end
