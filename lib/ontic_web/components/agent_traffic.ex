defmodule OnticWeb.AgentTraffic do
  @moduledoc """
  Who a message between agents is from or to, in as little room as tells them apart
  (ontic.web.threads.req.agent_traffic).

  A mark alone is enough on the desk for an agent of this machine whose mark nobody else on the
  page wears. Its name shows while the message is pointed at or has the focus. Any other agent
  has its name beside the mark, and so has every agent on the phone and on a touch screen.
  """
  use Phoenix.Component

  import OnticWeb.Components.Marks, only: [instance_tag: 1]
  import OnticWeb.CoreComponents, only: [icon: 1]

  @type agent :: %{name: String.t() | nil, mark: term(), instance: String.t() | nil}
  @typedoc "What an agent can share with another: its mark or its name."
  @type trait :: {:mark, {integer(), integer()}} | {:name, String.t() | nil}
  @type met :: %{trait() => MapSet.t()}

  @preview 200

  @doc "The agents that the messages of a thread's entry name."
  @spec agents(map()) :: [agent()]
  def agents(%{type: :sent, sender: %{by: :peer} = sender} = entry),
    do: [%{name: sender.name, mark: entry[:mark], instance: sender[:instance]}]

  def agents(%{type: :run, calls: calls}),
    do: for(%{recipient_id: _} = call <- calls, do: recipient(call))

  def agents(%{type: :remote_run, sent: sent}), do: Enum.map(sent, &recipient/1)
  def agents(_entry), do: []

  @doc "The agent that a message call wrote to."
  @spec recipient(map()) :: agent()
  def recipient(call),
    do: %{name: call.target, mark: call.recipient_mark, instance: call[:recipient_instance]}

  @doc "`met`, the agents of a page by what they can share, with those of `entry`."
  @spec meet(met(), map()) :: met()
  def meet(met, entry) do
    for agent <- agents(entry), {trait, who} <- traits(agent), reduce: met do
      met -> Map.update(met, trait, MapSet.new([who]), &MapSet.put(&1, who))
    end
  end

  @doc "What two or more agents in `met` share."
  @spec shared(met()) :: MapSet.t(trait())
  def shared(met),
    do: for({trait, who} <- met, MapSet.size(who) > 1, into: MapSet.new(), do: trait)

  @doc "`entry` with what its agents share with others in `met`."
  @spec share(map(), met()) :: map()
  def share(entry, met) do
    case agents(entry) do
      [] ->
        entry

      agents ->
        mine = for agent <- agents, {trait, _who} <- traits(agent), do: trait
        Map.put(entry, :shared, met |> Map.take(mine) |> shared())
    end
  end

  @doc "Whether the name stands beside the mark at rest on the desk too."
  @spec named?(agent(), MapSet.t(trait())) :: boolean()
  def named?(%{mark: %{shape: _, hue: _} = mark, instance: nil} = agent, shared) do
    mark[:inherited?] == true or mark[:dup] == true or
      Enum.any?(traits(agent), fn {trait, _who} -> trait in shared end)
  end

  def named?(_agent, _shared), do: true

  @doc "Whether the name needs its machine too, as another agent has the same one."
  @spec machine?(agent(), MapSet.t(trait())) :: boolean()
  def machine?(%{instance: nil}, _shared), do: false
  def machine?(%{name: name}, shared), do: {:name, name} in shared

  defp traits(%{mark: %{shape: shape, hue: hue}, name: name, instance: nil}),
    do: [{{:mark, {shape, hue}}, name}, {{:name, name}, nil}]

  defp traits(%{name: name, instance: instance}), do: [{{:name, name}, instance}]

  @doc "The start of a message as one line. The rest is in its body alone."
  @spec preview(String.t()) :: String.t()
  def preview(text) do
    # A cut before the split, so a very long text is not split whole.
    line = text |> String.slice(0, @preview * 4) |> String.split() |> Enum.join(" ")
    if String.length(line) > @preview, do: String.slice(line, 0, @preview) <> "…", else: line
  end

  attr :agent, :map, required: true
  attr :named?, :boolean, required: true
  attr :machine?, :boolean, default: false

  attr :reveal, :atom,
    required: true,
    values: [:grow, :tip],
    doc: "a name that is not at rest opens in the line, or stands in `tip/1` over the chips"

  @doc "The name after a mark, which the words for a screen reader say already."
  def short_name(assigns) do
    ~H"""
    <span
      data-name={if @named?, do: "rest", else: "hover"}
      data-reveal={!@named? && @reveal}
      aria-hidden="true"
      class="o-agent-name"
    >
      <span class="truncate">{@agent.name}</span>
      <.icon
        :if={@agent.instance}
        name="hero-server-stack-micro"
        class="size-3 shrink-0 text-icon"
      />
      <span :if={@machine?} class="truncate">{@agent.instance}</span>
    </span>
    """
  end

  attr :agent, :map, required: true

  @doc "The whole name of a chip's agent, over its group, while the chip is pointed at or focused."
  def tip(assigns) do
    ~H"""
    <span data-tip-name aria-hidden="true" class="o-agent-tip">
      <span class="truncate font-semibold text-ink">{@agent.name}</span>
      <.instance_tag :if={@agent.instance} name={@agent.instance} variant={:pill} />
    </span>
    """
  end

  @doc "The words on the way to an agent's thread."
  @spec open_label(String.t() | nil, String.t() | nil) :: String.t()
  def open_label(name, nil), do: "Open thread: #{name}"
  def open_label(name, instance), do: "Open thread: #{name} on #{instance}"
end
