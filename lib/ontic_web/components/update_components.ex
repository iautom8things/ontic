defmodule OnticWeb.UpdateComponents do
  @moduledoc """
  One machine's updates (ontic.web.shell.req.machine_updates): which build runs,
  what waits and why, how the last update went, and the owner's buttons. The
  Machines page and Settings, Updates draw the same row, and Home's cards use
  its words. `take/2` is what a tap does on either page. A linked machine's row
  comes from its last snapshot, and its taps go to that machine
  (ontic.web.shell.req.linked_updates).
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [lamp: 1]
  import OnticWeb.Components.Surfaces, only: [menu: 1]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ontic.Attention.Row
  alias Ontic.Fleet.Remote
  alias Ontic.Stamp
  alias Ontic.Updates.{Machine, Updater}

  @shown_files 8
  @pauses [
    {"For 4 hours", 4},
    {"For a day", 24},
    {"For 3 days", 72},
    {"For a week", 168},
    {"Until I resume", 0}
  ]

  attr :id, :string, required: true
  attr :name, :string, required: true, doc: "the machine"
  attr :status, :map, required: true, doc: "what `Ontic.Updates.Updater` says"
  attr :machine, :string, default: nil, doc: "a linked machine, nil for this one"
  attr :down, :boolean, default: false, doc: "it is out of reach, so its buttons are off"
  attr :here, :boolean, default: true, doc: "it takes its updates from this machine"
  attr :check, :boolean, default: false, doc: "offers a look for a newer build"

  def update_row(assigns) do
    {kind, word} = if assigns.down, do: {"quiet", "Offline"}, else: state(assigns.status)

    assigns =
      assign(assigns,
        kind: kind,
        word: word,
        pauses: @pauses,
        act: %{"phx-value-machine": assigns.machine, disabled: assigns.down}
      )

    ~H"""
    <div id={@id} data-state={@status.waiting && @status.waiting.why} class="grid gap-3 px-4 py-3">
      <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
        <.icon name="hero-computer-desktop" class="size-5 shrink-0 text-icon" />
        <h3 class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink">{@name}</h3>
        <.lamp id={@id <> "-lamp"} kind={@kind} variant={:text}>{@word}</.lamp>
      </div>
      <dl class="grid grid-cols-1 gap-x-4 gap-y-2 text-body-sm sm:grid-cols-2">
        <.fact id={@id <> "-runs"} label="Runs">
          Ontic
          <span class={@status.runs.version == nil && "font-mono"}>{Updater.name(@status.runs)}</span>
        </.fact>
        <.fact id={@id <> "-last"} label="Last update">
          {if @status.last, do: last_line(@status.last), else: "None yet"}
        </.fact>
        <.fact id={@id <> "-waiting"} label="Waiting">{waiting_line(@status)}</.fact>
        <.fact id={@id <> "-automatic"} label="Automatic updates">{automatic_line(@status)}</.fact>
      </dl>
      <.changed_files
        :if={approval?(@status)}
        id={@id <> "-files"}
        waiting={@status.waiting}
      />
      <p
        :if={@here and restart?(@status)}
        id={@id <> "-restart-note"}
        class="text-meta text-pretty text-graphite"
      >
        A restart now stops the running turns. They go on once Ontic is back.
      </p>
      <p :if={!@here} id={@id <> "-elsewhere"} class="text-meta text-pretty text-graphite">
        {elsewhere(@name)}
      </p>
      <div :if={@here} class="flex flex-wrap items-center gap-2">
        <.act
          :if={approval?(@status)}
          id={@id <> "-approve"}
          {@act}
          ask="approve"
          intent={:primary}
          phx-value-commit={@status.waiting.commit}
        >
          Approve
        </.act>
        <.act
          :if={@status.work == nil and not approval?(@status)}
          id={@id <> "-now"}
          {@act}
          ask="now"
          intent={if(ready?(@status), do: :primary, else: :secondary)}
        >
          Update now
        </.act>
        <.act :if={restart?(@status)} id={@id <> "-restart"} {@act} ask="restart">
          Restart now anyway
        </.act>
        <.act :if={@check and @status.work == nil} id={@id <> "-check"} {@act} ask="check">
          Check for updates
        </.act>
        <.menu
          :if={@status.automatic == :on and not @down}
          id={@id <> "-pause"}
          label="Pause automatic updates"
          title
          class="*:last:right-auto *:last:left-0"
        >
          <:trigger
            label="Pause automatic updates"
            chevron="hero-chevron-down-micro"
            class="inline-flex min-h-(--o-hit) items-center gap-1.5 rounded-md border border-edge px-3 text-meta font-semibold hover:bg-hover aria-expanded:bg-hover desk:min-h-(--o-control-sm)"
          >
            Pause
          </:trigger>
          <:item
            :for={{words, hours} <- @pauses}
            id={"#{@id}-pause-#{hours}"}
            on_pick={
              JS.push("machine-update", value: %{ask: "pause", hours: hours, machine: @machine})
            }
          >
            {words}
          </:item>
        </.menu>
        <.act :if={@status.automatic == :paused} id={@id <> "-resume"} {@act} ask="resume">
          Resume
        </.act>
        <.act :if={@status.automatic == :off} id={@id <> "-on"} {@act} ask="on" intent={:tertiary}>
          Turn on automatic updates
        </.act>
        <.act
          :if={@status.back && @status.work == nil}
          id={@id <> "-back"}
          {@act}
          ask="back"
          intent={:tertiary}
        >
          Go back to {Updater.name(@status.back)}
        </.act>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :ask, :string, required: true
  attr :intent, :atom, default: :secondary
  attr :rest, :global, include: ~w(disabled)
  slot :inner_block, required: true

  defp act(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      size="sm"
      intent={@intent}
      phx-click="machine-update"
      phx-value-ask={@ask}
      phx-disable-with="Asking"
      {@rest}
    >
      {render_slot(@inner_block)}
    </.button>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <dt class="text-meta text-graphite">{@label}</dt>
      <dd class="wrap-anywhere text-ink">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  @doc """
  The machines on an approval's card: how far each is, with Restart now while it
  waits for its agents, and Update now where the update did not go in.
  """
  attr :id, :string, required: true
  attr :row, :string, required: true, doc: "the card's row, which its taps name"
  attr :machines, :list, required: true, doc: "`t:Ontic.Attention.Updates.machine/0`"
  attr :problems, :map, default: %{}, doc: "why the last tap did nothing, by machine"
  attr :sending, :boolean, default: false

  def machine_steps(assigns) do
    ~H"""
    <ul id={@id} class="grid min-w-0 divide-y divide-line">
      <li
        :for={machine <- @machines}
        id={@id <> "-" <> Row.dom_id([machine.name])}
        data-stage={Updater.stage(machine.status)}
        class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 py-2 first:pt-0 last:pb-0"
      >
        <div class="grid min-w-0 flex-1 basis-48 gap-0.5">
          <p class="truncate text-body-sm font-semibold text-ink">{machine.name}</p>
          <.lamp kind={step_kind(machine)} variant={:text}>{step(machine)}</.lamp>
          <p
            :if={note = @problems[machine.name] || step_note(machine)}
            class="text-meta text-pretty wrap-anywhere text-graphite"
          >
            {note}
          </p>
        </div>
        <.button
          :for={{ask, words} <- List.wrap(step_action(machine))}
          id={@id <> "-" <> Row.dom_id([machine.name, ask])}
          type="button"
          size="sm"
          intent={:secondary}
          phx-click="att_update"
          phx-value-row={@row}
          phx-value-ask={ask}
          phx-value-machine={machine.name}
          phx-disable-with="Asking"
          disabled={@sending}
        >
          {words}
        </.button>
      </li>
    </ul>
    <p
      :if={Enum.any?(@machines, &match?({"restart", _}, step_action(&1)))}
      id={@id <> "-note"}
      class="text-meta text-pretty text-graphite"
    >
      Restart now stops the running turns. They go on after it.
    </p>
    """
  end

  defp step(%{status: status, down: down}) do
    case {Updater.stage(status), down} do
      {:ask, true} -> "Offline, not approved"
      {:ask, false} -> "Waits for your approval"
      {:approved, _} -> "Approved"
      {:quiet, true} -> "Approved, does not answer"
      {:quiet, false} -> quiet_line(status)
      {:installing, _} -> "Installing"
      {:runs, _} -> "Runs " <> Updater.name(status.runs)
      {:stopped, _} -> "Not installed"
    end
  end

  defp step_kind(%{status: status, down: down}) do
    case Updater.stage(status) do
      :ask -> if(down, do: "quiet", else: "turn")
      :runs -> "done"
      :stopped -> "stuck"
      _under_way -> "live"
    end
  end

  defp step_note(%{status: status, down: down} = machine) do
    case {Updater.stage(status), down} do
      {:ask, _} when not machine.here? -> elsewhere(machine.name)
      {:ask, true} -> "Approve it once it is back."
      {:ask, false} -> if status.asked, do: "The files changed again since you approved."
      {:approved, false} -> "It gets the build now."
      {:quiet, true} -> "It restarts for the update, or it is offline."
      {:installing, _} -> "Ontic restarts. This takes a minute or two."
      {:stopped, _} -> status.waiting.text
      _nothing -> nil
    end
  end

  defp step_action(%{down: true}), do: nil
  defp step_action(%{here?: false}), do: nil

  defp step_action(%{status: status}) do
    case Updater.stage(status) do
      :quiet -> {"restart", "Restart now"}
      :stopped -> {"now", "Update now"}
      _none -> nil
    end
  end

  # As `OnticWeb.Peer.Scope` words its refusal.
  defp elsewhere(name), do: "Approve updates on #{name}."

  defp quiet_line(%{agents: 1}), do: "Waiting for 1 agent to pause"
  defp quiet_line(%{agents: 0}), do: "Waiting for a background job"
  defp quiet_line(%{agents: nil}), do: "Waiting for its agents to pause"
  defp quiet_line(%{agents: agents}), do: "Waiting for #{agents} agents to pause"

  @doc "The files an approval is about, and where to read what changed in them."
  attr :id, :string, required: true
  attr :waiting, :map, required: true, doc: "`files` and `compare`, one address or a list"

  def changed_files(assigns) do
    {shown, more} = Enum.split(assigns.waiting.files, @shown_files)

    assigns =
      assign(assigns,
        shown: shown,
        more: length(more),
        compares: assigns.waiting.compare |> List.wrap() |> Enum.with_index(1)
      )

    ~H"""
    <div id={@id} class="grid min-w-0 gap-2 rounded-lg bg-well px-3.5 py-2.5 text-body-sm">
      <p class="text-ink-2">
        These files build, check or install Ontic. Read what changed before you approve.
      </p>
      <ul class="grid gap-0.5 font-mono text-code text-ink">
        <li :for={file <- @shown} class="wrap-anywhere">{file}</li>
        <li :if={@more > 0} class="font-sans text-meta text-graphite">and {@more} more</li>
      </ul>
      <.link
        :for={{compare, n} <- @compares}
        id={@id <> "-compare" <> if(n > 1, do: "-#{n}", else: "")}
        href={compare}
        target="_blank"
        rel="noopener noreferrer"
        class="inline-flex min-h-(--o-hit) items-center gap-1.5 text-ink underline decoration-line-strong underline-offset-2 desk:min-h-0"
      >
        Read the changes on GitHub{if length(@compares) > 1, do: " (#{n} of #{length(@compares)})"}
        <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5" />
      </.link>
    </div>
    """
  end

  @doc "What an update that failed did, and the build that runs now."
  attr :id, :string, required: true
  attr :update, :map, required: true
  attr :machine, :string, default: nil

  def failed_update(assigns) do
    ~H"""
    <.failure
      id={@id <> "-failure"}
      failure={
        Ontic.Diagnose.failure(
          what: "Updating Ontic",
          error: @update.last.text,
          at: @update.last.at,
          host: @machine,
          modules: ["Ontic.Updates.Updater"],
          page: "/instances"
        )
      }
    >
      {@update.last.text || "The updater gave no reason."}
    </.failure>
    <p id={@id <> "-runs"} class="text-body-sm text-ink-2">
      Ontic {Updater.name(@update.runs)} runs now. The update failed {Stamp.at(@update.last.at)}.
      Ontic does not take that build again by itself. Update now on Machines tries it once more.
    </p>
    """
  end

  ## Words

  @doc "Whether a build waits only for the owner."
  @spec approval?(Updater.status()) :: boolean()
  def approval?(status), do: Updater.stage(status) == :ask

  defp ready?(status), do: match?(%{why: why} when why in [:ready, :quiet], status.waiting)

  # Only work that runs holds this one back.
  defp restart?(%{work: work, waiting: waiting}),
    do: work == :waiting or (work == nil and match?(%{why: :quiet}, waiting))

  defp state(status) do
    case Updater.stage(status) do
      :ask -> {"turn", "Needs your approval"}
      :approved -> {"live", "Approved"}
      :installing -> {"live", "Updating"}
      _other -> update_state(status)
    end
  end

  defp update_state(%{work: :checking}), do: {"live", "Checking"}
  defp update_state(%{work: :waiting}), do: {"live", "Waiting for quiet"}
  defp update_state(%{last: %{ok: false}}), do: {"stuck", "Update failed"}
  defp update_state(%{automatic: :paused}), do: {"quiet", "Paused"}
  defp update_state(%{waiting: %{why: :hold}}), do: {"quiet", "On hold"}
  defp update_state(%{waiting: %{why: :building}}), do: {"quiet", "Still building"}
  defp update_state(%{waiting: %{why: :quiet}}), do: {"quiet", "Waiting for quiet"}
  defp update_state(%{waiting: %{why: :ready}}), do: {"live", "Update ready"}
  defp update_state(%{waiting: nil}), do: {"done", "Up to date"}
  defp update_state(_status), do: {"quiet", "Not updated"}

  defp waiting_line(status) do
    case Updater.stage(status) do
      :ask -> "#{approval_name(status.waiting)} needs your approval."
      :approved -> "It is approved and gets the build now."
      :installing -> "Switching now. Ontic restarts."
      _other -> updater_line(status)
    end
  end

  defp updater_line(%{work: :checking}), do: "Looking for a newer build."

  defp updater_line(%{agents: agents} = status) when is_integer(agents) and agents > 0,
    do: quiet_line(status) <> "."

  defp updater_line(%{work: :waiting, waiting: %{why: :quiet, text: text}}) when text != nil,
    do: text

  defp updater_line(%{work: :waiting}), do: "Ontic switches once it is quiet."
  defp updater_line(%{waiting: nil}), do: "Nothing"
  defp updater_line(%{waiting: %{text: text}}), do: text || "The updater gave no reason."

  @doc "The build an approval is about, as a title names it."
  @spec approval_name(Updater.waiting()) :: String.t()
  def approval_name(waiting), do: "Ontic " <> Updater.name(waiting)

  defp last_line(%{ok: true, at: at, agents: %{worked: worked, going: going}}) when worked > 0 do
    word = if worked == 1, do: "agent", else: "agents"
    start = if going == worked, do: "Fine", else: "Went in"
    "#{start} #{Stamp.at(at)}. #{going} of #{worked} #{word} went on."
  end

  defp last_line(%{ok: true, at: at}), do: "Fine " <> Stamp.at(at)
  defp last_line(%{at: at} = last), do: "Failed #{Stamp.at(at)}. #{last.text}"

  defp automatic_line(%{automatic: :on}), do: "On"
  defp automatic_line(%{automatic: :off}), do: "Switched off"
  defp automatic_line(%{paused_until: nil}), do: "Paused"
  defp automatic_line(%{paused_until: until}), do: "Paused until " <> Stamp.stamp(until)

  ## Taps

  @doc """
  What a tap on a row does: asks the updater and says so in a flash. The page
  draws the status that comes back on the topic.
  """
  @spec take(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def take(socket, params) do
    with action when action != nil <- Updater.action(params),
         {:ok, status} <- ask(params["machine"], action) do
      socket = if params["machine"], do: socket, else: assign(socket, :machine_update, status)
      put_flash(socket, :info, done(action))
    else
      nil -> socket
      {:error, reason} -> put_flash(socket, :error, problem(reason))
    end
  end

  # What a machine answers whose Ontic still ties an approval to one commit.
  @older_refusal "Another build waits now. Read its changes first."
  # And one whose Ontic updates for no link with one domain, and does not say so.
  @older_link "Nothing by that name is shared with your machine."

  @doc "Asks the updater of the linked `machine`, or of this one with nil."
  @spec ask(String.t() | nil, Updater.action()) :: {:ok, Updater.status()} | {:error, term()}
  def ask(nil, action), do: Machine.run(action)

  def ask(machine, action) do
    case Remote.operate_update(machine, action) do
      # A look there brings the build that waits now to this page, for the next tap.
      {:error, {:refused, @older_refusal}} = refused ->
        _ = Remote.operate_update(machine, :check)
        refused

      {:error, {:refused, @older_link}} ->
        {:error, {:refused, elsewhere(machine)}}

      answer ->
        answer
    end
  end

  @doc "What the flash says once the updater took an action."
  @spec done(Updater.action()) :: String.t()
  def done({:approve, _commit}), do: "Approved. It goes in as soon as Ontic is quiet."
  def done({:pause, _hours}), do: "Automatic updates are paused."
  def done(:restart), do: "Ontic restarts now."
  def done(:now), do: "The newest build goes in as soon as Ontic is quiet."
  def done(:back), do: "Ontic goes back as soon as it is quiet."
  def done(:check), do: "Looking for a newer build."
  def done(action) when action in [:resume, :on], do: "Automatic updates are on."

  @doc "Why the updater did not take an action, and what comes next."
  @spec problem(term()) :: String.t()
  def problem({:refused, text}), do: text
  def problem(:updating), do: "That machine's Ontic is too old for this."

  def problem(reason) when reason in [:offline, :timeout],
    do: "That machine did not answer. Try again once it is back."

  def problem(text) when is_binary(text) and text != "" do
    if text =~ "already",
      do: "An update is already under way.",
      else: "The updater refused: " <> String.replace(text, ~r/\A[a-z-]+: /, "")
  end

  def problem(_reason), do: "Could not reach this machine's updater. Try again."
end
