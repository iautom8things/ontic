defmodule OnticWeb.UpdateComponents do
  @moduledoc """
  One machine's updates (ontic.web.shell.req.machine_updates): which build runs,
  what waits and why, how the last update went, and the owner's buttons. The
  Machines page and Settings, Updates draw the same row, and Home's cards use
  its words. `take/2` is what a tap does on either page.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [lamp: 1]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ontic.Stamp
  alias Ontic.Updates.{Machine, Updater}

  @shown_files 8

  attr :id, :string, required: true
  attr :name, :string, required: true, doc: "the machine"
  attr :status, :map, required: true, doc: "what `Ontic.Updates.Updater` says"
  attr :confirm, :boolean, default: false, doc: "Go back was tapped once"
  attr :check, :boolean, default: false, doc: "offers a look for a newer build"

  def update_row(assigns) do
    {kind, word} = state(assigns.status)
    assigns = assign(assigns, kind: kind, word: word)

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
      <p :if={@confirm} id={@id <> "-confirm"} class="text-body-sm text-ink-2">
        Ontic restarts on {Updater.name(@status.back)} and stays there until a newer build comes.
      </p>
      <div class="flex flex-wrap items-center gap-2">
        <%= if @confirm do %>
          <.act id={@id <> "-back-yes"} ask="back" intent={:primary}>Go back</.act>
          <.act id={@id <> "-back-no"} ask="back-cancel" intent={:tertiary}>Cancel</.act>
        <% else %>
          <.act
            :if={approval?(@status)}
            id={@id <> "-approve"}
            ask="approve"
            intent={:primary}
            phx-value-commit={@status.waiting.commit}
          >
            Approve
          </.act>
          <.act
            :if={update_now?(@status)}
            id={@id <> "-now"}
            ask="now"
            intent={if(ready?(@status), do: :primary, else: :secondary)}
          >
            Update now
          </.act>
          <.act :if={@check and @status.work == nil} id={@id <> "-check"} ask="check">
            Check for updates
          </.act>
          <.act :if={@status.automatic == :on} id={@id <> "-pause"} ask="pause" intent={:tertiary}>
            Pause for a day
          </.act>
          <.act :if={@status.automatic == :paused} id={@id <> "-resume"} ask="resume">
            Resume
          </.act>
          <.act :if={@status.automatic == :off} id={@id <> "-on"} ask="on" intent={:tertiary}>
            Turn on automatic updates
          </.act>
          <.act
            :if={@status.back && @status.work == nil}
            id={@id <> "-back"}
            ask="back-ask"
            intent={:tertiary}
          >
            Go back to {Updater.name(@status.back)}
          </.act>
        <% end %>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :ask, :string, required: true
  attr :intent, :atom, default: :secondary
  attr :rest, :global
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

  @doc "The files an approval is about, and where to read what changed in them."
  attr :id, :string, required: true
  attr :waiting, :map, required: true

  def changed_files(assigns) do
    {shown, more} = Enum.split(assigns.waiting.files, @shown_files)
    assigns = assign(assigns, shown: shown, more: length(more))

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
        :if={@waiting.compare}
        id={@id <> "-compare"}
        href={@waiting.compare}
        target="_blank"
        rel="noopener noreferrer"
        class="inline-flex min-h-(--o-hit) items-center gap-1.5 text-ink underline decoration-line-strong underline-offset-2 desk:min-h-0"
      >
        Read the changes on GitHub
        <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5" />
      </.link>
    </div>
    """
  end

  ## Words

  @doc "Whether a build waits only for the owner."
  @spec approval?(Updater.status()) :: boolean()
  def approval?(status), do: match?(%{why: :approval}, status.waiting)

  defp ready?(status), do: match?(%{why: why} when why in [:ready, :quiet], status.waiting)

  defp update_now?(status),
    do: status.work == nil and status.automatic != :paused and not approval?(status)

  defp state(%{work: :installing}), do: {"live", "Updating"}
  defp state(%{work: :checking}), do: {"live", "Checking"}
  defp state(%{work: :waiting}), do: {"live", "Waiting for quiet"}
  defp state(%{waiting: %{why: :approval}}), do: {"turn", "Needs your approval"}
  defp state(%{last: %{ok: false}}), do: {"stuck", "Update failed"}
  defp state(%{automatic: :paused}), do: {"quiet", "Paused"}
  defp state(%{waiting: %{why: :hold}}), do: {"quiet", "On hold"}
  defp state(%{waiting: %{why: :building}}), do: {"quiet", "Still building"}
  defp state(%{waiting: %{why: :quiet}}), do: {"quiet", "Waiting for quiet"}
  defp state(%{waiting: %{why: :ready}}), do: {"live", "Update ready"}
  defp state(%{waiting: nil}), do: {"done", "Up to date"}
  defp state(_status), do: {"quiet", "Not updated"}

  defp waiting_line(%{work: :installing}), do: "Switching now. Ontic restarts."
  defp waiting_line(%{work: :checking}), do: "Looking for a newer build."
  defp waiting_line(%{work: :waiting}), do: "The newest build goes in once Ontic is quiet."
  defp waiting_line(%{waiting: nil}), do: "Nothing"

  defp waiting_line(%{waiting: %{why: :approval} = waiting}),
    do: "#{approval_name(waiting)} needs your approval."

  defp waiting_line(%{waiting: %{text: text}}), do: text || "The updater gave no reason."

  @doc "The build an approval is about, as a title names it."
  @spec approval_name(Updater.waiting()) :: String.t()
  def approval_name(waiting), do: "Ontic " <> Updater.name(waiting)

  defp last_line(%{ok: true, at: at}), do: "Fine " <> Stamp.at(at)
  defp last_line(%{at: at} = last), do: "Failed #{Stamp.at(at)}. #{last.text}"

  defp automatic_line(%{automatic: :on}), do: "On"
  defp automatic_line(%{automatic: :off}), do: "Switched off"
  defp automatic_line(%{paused_until: nil}), do: "Paused"
  defp automatic_line(%{paused_until: until}), do: "Paused until " <> Stamp.stamp(until)

  ## Taps

  @doc """
  What a tap on a row does: asks the updater and says so in a flash. The page
  keeps `:update_confirm` and draws the status that comes back on the topic.
  """
  @spec take(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def take(socket, %{"ask" => "back-ask"}), do: assign(socket, :update_confirm, true)
  def take(socket, %{"ask" => "back-cancel"}), do: assign(socket, :update_confirm, false)

  def take(socket, params) do
    socket = assign(socket, :update_confirm, false)

    with action when action != nil <- action(params),
         {:ok, status} <- Machine.run(action) do
      socket |> assign(:machine_update, status) |> put_flash(:info, done(action))
    else
      nil -> socket
      {:error, reason} -> put_flash(socket, :error, problem(reason))
    end
  end

  defp action(%{"ask" => "approve", "commit" => commit}), do: {:approve, commit}
  defp action(%{"ask" => "pause"}), do: {:pause, 24}
  defp action(%{"ask" => "now"}), do: :now
  defp action(%{"ask" => "check"}), do: :check
  defp action(%{"ask" => "back"}), do: :back
  defp action(%{"ask" => "resume"}), do: :resume
  defp action(%{"ask" => "on"}), do: :on
  defp action(_params), do: nil

  @doc "What the flash says once the updater took an action."
  @spec done(Updater.action()) :: String.t()
  def done({:approve, _commit}), do: "Approved. It goes in as soon as Ontic is quiet."
  def done({:pause, _hours}), do: "Updates are paused for a day."
  def done(:now), do: "The newest build goes in as soon as Ontic is quiet."
  def done(:back), do: "Ontic goes back as soon as it is quiet."
  def done(:check), do: "Looking for a newer build."
  def done(action) when action in [:resume, :on], do: "Automatic updates are on."

  @doc "Why the updater did not take an action, and what comes next."
  @spec problem(term()) :: String.t()
  def problem(:changed), do: "Another build waits now. Read its changes first."

  def problem(text) when is_binary(text) and text != "" do
    if text =~ "already",
      do: "An update is already under way.",
      else: "The updater refused: " <> String.replace(text, ~r/\A[a-z-]+: /, "")
  end

  def problem(_reason), do: "Could not reach this machine's updater. Try again."
end
