defmodule OnticWeb.SwarmComponents do
  @moduledoc """
  A swarm on the page of the thread that coordinates it (ontic.web.threads.req.swarm_card): its
  card where it was started, and its section in the Inspector's Activity.

  Both draw the view of `OnticWeb.ThreadLive.Swarm`, which holds the goal, the members and the
  newest post.
  """
  use OnticWeb, :html

  alias Ontic.Agents.Presence
  alias OnticWeb.ShellComponents

  @shown 5
  @order [:waiting, :stuck, :working, :idle, :off]

  attr :swarm, :map, required: true
  attr :all?, :boolean, default: false, doc: "whether the members past the fifth show"

  @doc "The card: who works on it and how, the first five by urgency, and the newest post."
  def card(assigns) do
    members = by_urgency(assigns.swarm.members)
    more = if assigns.all?, do: 0, else: max(length(members) - @shown, 0)
    {kind, word} = rollup(assigns.swarm)

    assigns =
      assign(assigns,
        shown: Enum.take(members, length(members) - more),
        more: more,
        kind: kind,
        word: word,
        dom: "swarm-" <> assigns.swarm.id
      )

    ~H"""
    <section id={@dom} data-entry="swarm" class="o-council">
      <header>
        <h3 class="line-clamp-2">Swarm on {@swarm.goal}</h3>
        <ShellComponents.lamp kind={@kind} variant={:text}>{@word}</ShellComponents.lamp>
      </header>
      <ul phx-no-format><li :for={m <- @shown} id={@dom <> "-" <> m.handle}><.link navigate={m.path || "/workers"} class="o-council-row"><.harness_mark harness={m.harness} /><span><b>@{m.handle}</b><i>{m.title}</i></span><.member_state member={m} /><span class="hero-chevron-right-micro"></span></.link></li></ul>
      <div :if={@more > 0} class="px-1 pb-1">
        <.button
          id={@dom <> "-more"}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="swarm_more"
          phx-value-id={@swarm.id}
          class="justify-start gap-1.5"
        >
          <.icon name="hero-chevron-right-micro" class="size-3.5 text-icon" />
          <span class="text-graphite">{@more} more</span>
        </.button>
      </div>
      <p :if={@swarm.newest} id={@dom <> "-newest"} class="px-3 pb-2 text-meta text-graphite">
        <span class="line-clamp-2">
          <span class="font-semibold text-ink">{author(@swarm.newest.from)}</span> {@swarm.newest.text}
        </span>
      </p>
    </section>
    """
  end

  attr :swarms, :list, required: true

  @doc "The Swarm section of Activity, above the workers: the goal and how many do what."
  def activity(assigns) do
    ~H"""
    <section id="inspector-swarm" class="grid min-w-0 grid-cols-1 gap-2">
      <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">Swarm</h3>
      <ul class="grid min-w-0 grid-cols-1 gap-2">
        <li
          :for={swarm <- @swarms}
          id={"insp-swarm-" <> swarm.id}
          class="flex items-center justify-between gap-2 rounded-lg border border-line bg-raised px-3 py-2 text-meta"
        >
          <span class="grid min-w-0 flex-1 grid-cols-1">
            <span class="truncate font-semibold text-ink">{upcase_first(swarm.goal)}</span>
            <span class="truncate text-caption text-graphite">{counts(swarm.members)}</span>
          </span>
        </li>
      </ul>
    </section>
    """
  end

  attr :member, :map, required: true

  defp member_state(assigns) do
    ~H"""
    <ShellComponents.lamp kind={lamp_kind(@member.presence)} variant={:text}>
      {Presence.word(@member.presence)}
    </ShellComponents.lamp>
    """
  end

  @doc "How many members do what, as one line."
  @spec counts([map()]) :: String.t()
  def counts(members) do
    words = [
      working: "working",
      waiting: "waiting on you",
      stuck: "stuck",
      idle: "idle",
      off: "off"
    ]

    found = Enum.frequencies_by(members, & &1.presence)
    Enum.map_join(for({state, word} <- words, n = found[state], do: "#{n} #{word}"), ", ", & &1)
  end

  defp by_urgency(members) do
    Enum.sort_by(members, &Enum.find_index(@order, fn state -> state == &1.presence end))
  end

  defp rollup(%{status: status}) when status in [:finished, :stopped],
    do: {"quiet", status |> Atom.to_string() |> String.capitalize()}

  defp rollup(%{members: members}) do
    here = Enum.map(members, & &1.presence)
    presence = Enum.find(@order, :idle, &(&1 in here))
    {lamp_kind(presence), Presence.word(presence)}
  end

  defp lamp_kind(:waiting), do: "turn"
  defp lamp_kind(:working), do: "live"
  defp lamp_kind(:stuck), do: "stuck"
  defp lamp_kind(_quiet), do: "quiet"

  @doc "Who wrote a post: a member's @handle, the owner or Ontic."
  @spec author(String.t() | atom()) :: String.t()
  def author(:owner), do: "You"
  def author(:ontic), do: "Ontic"
  def author(handle), do: "@" <> handle

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(text), do: text
end
