defmodule OnticWeb.InstancesLive.TeardownSection do
  @moduledoc """
  How a temporary machine stands before its end, and what the owner can do about it
  (ontic.web.shell.req.teardown): on its own page, or with `machine` in the sheet of a linked one.
  `OnticWeb.LinkedTeardown` reads and acts. While it is open it asks again every few seconds.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Fleet.Copies.{Retire, Runner}
  alias Ontic.Stamp
  alias OnticWeb.{LinkedTeardown, MachineView}

  @look_ms to_timeout(second: 3)
  @idle_ms to_timeout(second: 30)
  @retire_ms to_timeout(second: 1)

  @impl Phoenix.LiveComponent
  # A retired machine is not asked any more, since its link is off.
  def update(%{look: _now}, %{assigns: %{retired_at: %DateTime{}}} = socket), do: {:ok, socket}
  def update(%{look: _now}, socket), do: {:ok, ask(socket)}
  def update(%{retire: params}, socket), do: {:ok, send_tap(socket, "retire", params)}
  def update(_assigns, %{assigns: %{machine: _open}} = socket), do: {:ok, socket}

  def update(%{machine: machine}, socket) do
    socket =
      assign(socket,
        machine: machine,
        here: nil,
        error: nil,
        busy: nil,
        timer: nil,
        retired_at: machine && Retire.at(machine),
        anyway?: false,
        ticked: MapSet.new(),
        left_out: MapSet.new()
      )

    ask? = connected?(socket) and socket.assigns.retired_at == nil
    {:ok, if(ask?, do: ask(socket), else: socket)}
  end

  @impl Phoenix.LiveComponent
  def handle_event("folder", %{"name" => name}, %{assigns: %{left_out: out}} = socket) do
    change = if name in out, do: &MapSet.delete/2, else: &MapSet.put/2
    {:noreply, assign(socket, left_out: change.(out, name))}
  end

  def handle_event("copy", %{"id" => id}, socket) do
    with %{fix: :copy, names: names} <- line(socket, id),
         [_ | _] = names <- names -- MapSet.to_list(socket.assigns.left_out) do
      {:noreply, act(socket, "folders", %{"names" => names})}
    else
      _none -> {:noreply, socket}
    end
  end

  def handle_event("prepare", _params, socket), do: {:noreply, act(socket, "prepare")}
  def handle_event("stop", _params, socket), do: {:noreply, act(socket, "stop")}

  def handle_event("retire", _params, %{assigns: %{machine: "" <> _}} = socket),
    do: {:noreply, act(socket, "retire", %{"accept" => []})}

  def handle_event("anyway", _params, socket),
    do: {:noreply, assign(socket, anyway?: not socket.assigns.anyway?, ticked: MapSet.new())}

  # A line that changed has another mark, so it is not ticked any more.
  def handle_event("tick", %{"id" => id}, %{assigns: %{ticked: ticked}} = socket) do
    with %{mark: mark} <- line(socket, id) do
      change = if mark in ticked, do: &MapSet.delete/2, else: &MapSet.put/2
      {:noreply, assign(socket, ticked: change.(ticked, mark))}
    else
      _gone -> {:noreply, socket}
    end
  end

  def handle_event("lose", _params, %{assigns: %{machine: "" <> _, ticked: ticked}} = socket) do
    if all_ticked?(socket.assigns.here, ticked),
      do: {:noreply, act(socket, "retire", %{"accept" => MapSet.to_list(ticked)})},
      else: {:noreply, socket}
  end

  def handle_event("pick", %{"id" => id, "domain" => domain}, socket) do
    with %{fix: :pick, about: place} <- line(socket, id) do
      {:noreply, act(socket, "pick", %{"place" => place, "domain" => domain})}
    else
      _gone -> {:noreply, socket}
    end
  end

  # Only what the page shows goes.
  def handle_event("push", %{"id" => id}, socket) do
    with %{fix: :push, about: repo, names: names} <- line(socket, id) do
      {:noreply, act(socket, "push", %{"repo" => repo, "names" => names})}
    else
      _gone -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp line(%{assigns: %{here: %{lost: lost}}}, id), do: Enum.find(lost, &(&1.id == id))
  defp line(_socket, _id), do: nil

  defp all_ticked?(%{lost: lost}, ticked), do: Enum.all?(lost, &(&1.mark in ticked))
  defp all_ticked?(_here, _ticked), do: false

  # One tap goes out at a time, and none twice.
  defp act(socket, set, params \\ %{})

  defp act(%{assigns: %{busy: nil}} = socket, set, params),
    do: socket |> assign(busy: set, error: nil) |> send_tap(set, params)

  defp act(socket, _set, _params), do: socket

  defp send_tap(%{assigns: %{machine: machine}} = socket, set, params) do
    params = Map.put(params, "set", set)
    start_async(socket, :tap, fn -> {params, LinkedTeardown.ask(machine, params)} end)
  end

  defp ask(%{assigns: %{machine: machine}} = socket),
    do: start_async(socket, :look, fn -> LinkedTeardown.ask(machine, %{"set" => "look"}) end)

  defp again(%{assigns: %{timer: timer, here: here}} = socket) do
    if timer, do: Process.cancel_timer(timer)
    wait = if here == nil or here.state == :off, do: @idle_ms, else: @look_ms
    assign(socket, timer: send_update_after(socket.assigns.myself, %{look: true}, wait))
  end

  # What a look found before the tap is old by then.
  @impl Phoenix.LiveComponent
  def handle_async(:look, _old, %{assigns: %{busy: "" <> _}} = socket), do: {:noreply, socket}

  def handle_async(:look, _old, %{assigns: %{retired_at: %DateTime{}}} = socket),
    do: {:noreply, socket}

  def handle_async(:look, {:ok, {:ok, here}}, socket),
    do: {:noreply, socket |> assign(here: here, error: nil) |> again()}

  def handle_async(:look, failed, socket),
    do: {:noreply, socket |> assign(error: why(failed)) |> again()}

  # That machine looks once more first, and is asked until it has.
  def handle_async(:tap, {:ok, {params, {:ok, %{since: "" <> _ = since}}}}, socket) do
    params = Map.put(params, "since", since)
    send_update_after(socket.assigns.myself, %{retire: params}, @retire_ms)
    {:noreply, socket}
  end

  def handle_async(:tap, {:ok, {_params, {:ok, here}}}, %{assigns: %{machine: machine}} = socket) do
    socket = assign(socket, here: here, busy: nil, retired_at: machine && Retire.at(machine))

    {:noreply, if(socket.assigns.retired_at, do: socket, else: again(socket))}
  end

  def handle_async(:tap, {:ok, {_params, failed}}, socket),
    do: {:noreply, socket |> assign(busy: nil, error: why({:ok, failed})) |> again()}

  def handle_async(:tap, exit, socket),
    do: {:noreply, socket |> assign(busy: nil, error: why(exit)) |> again()}

  defp why({:ok, {:error, %{base: why}}}), do: why
  defp why(_exit), do: "That went wrong. Try again."

  @impl Phoenix.LiveComponent
  def render(assigns) do
    here = assigns.here
    name = assigns.machine || (here && here.name)

    assigns =
      assign(assigns,
        name: name,
        state: if(assigns.retired_at, do: :retired_here, else: here && here.state),
        to: here && words(here.to),
        copies: here && copies(assigns.machine, here)
      )

    ~H"""
    <section
      id="teardown"
      aria-label={"Copies and teardown of #{@name}"}
      class={["grid grid-cols-1 gap-3 py-3.5", @machine && "border-y border-line"]}
    >
      <p id="teardown-summary" class="text-body-sm text-ink-2">
        Temporary<span :if={@copies}> · {@copies}</span>
      </p>

      <p
        :if={@here == nil and @error == nil and @retired_at == nil}
        id="teardown-loading"
        role="status"
        class="flex items-center gap-2 text-meta text-graphite"
      >
        <.spinner size="sm" /> Asking {@name}
      </p>

      <div :if={@error} id="teardown-error" role="alert">
        <.field_error>{@error}</.field_error>
      </div>

      <%= case @state do %>
        <% nil -> %>
        <% :retired_here -> %>
          <.lamp kind="done" variant={:text} size="body">Retired</.lamp>
          <p id="teardown-retired" class="text-meta text-ink-2">
            You retired {@name} {Stamp.at(@retired_at, DateTime.utc_now())}. Its copies and its usage stay here. Delete the machine where you host it.
          </p>
          <p class="text-meta text-graphite">
            Ontic switched the link to {@name} off. Switch it on again with Change this link to undo this.
          </p>
        <% :retired when @here.retired != nil -> %>
          <.lamp kind="done" variant={:text} size="body">Retired</.lamp>
          <p id="teardown-retired" class="text-meta text-ink-2">
            Retired by {@here.retired.by} at {Stamp.clock(@here.retired.at)}. {@name} starts nothing new.
          </p>
          <.leave id="teardown-stop" myself={@myself} busy={@busy} label="Keep using it" />
          <p class="text-meta text-graphite">
            {@name} then starts work again. {@here.retired.by} still has the link off. Switch it on there.
          </p>
        <% :retired -> %>
        <% :off -> %>
          <.button
            id="teardown-prepare"
            intent={:secondary}
            size="sm"
            phx-click="prepare"
            phx-target={@myself}
            disabled={@busy != nil}
            class="justify-self-start"
          >
            Prepare for teardown
          </.button>
          <p class="text-meta text-graphite">
            {if @to == "",
              do: "No linked machine keeps its copies yet, so all of it would be lost.",
              else: "#{@name} then starts nothing new, and Ontic checks that #{@to} has everything."}
          </p>
        <% :copying -> %>
          <div class="grid grid-cols-1 gap-2" aria-live="polite">
            <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
              <.lamp kind="live" variant={:text} size="body">Copying</.lamp>
              <span id="teardown-left" class="text-meta text-ink-2 tabular-nums">{left(@here)}</span>
            </div>
            <.meter
              :if={@here.read.bytes > 0}
              id="teardown-meter"
              label={left(@here)}
              value={share(@here)}
              tone={:ink}
            />
          </div>
          <ul
            :if={@here.waits != []}
            id="teardown-waits"
            class="grid grid-cols-1 gap-1 text-meta text-ink-2"
          >
            <li :for={line <- @here.waits} id={"teardown-" <> line.id} class="break-words">
              {line.words}
            </li>
          </ul>
          <p class="text-meta text-graphite">
            {@name} starts nothing new meanwhile. Turns that run go on to their end.
          </p>
          <.leave id="teardown-stop" myself={@myself} busy={@busy} label="Stop preparing" />
        <% :would_lose -> %>
          <div
            class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1"
            aria-live="polite"
          >
            <.lamp kind="turn" variant={:text} size="body">Would lose</.lamp>
            <span id="teardown-count" class="text-meta text-ink-2 tabular-nums">
              {things(length(@here.lost))}
            </span>
          </div>
          <ul id="teardown-lost" class="divide-y divide-line border-y border-line">
            <.lost
              :for={line <- @here.lost}
              line={line}
              machine={@machine}
              to={@to}
              left_out={@left_out}
              busy={@busy}
              myself={@myself}
            />
          </ul>
          <.gone count={@here.gone} />
          <p class="rounded-lg bg-well p-3 text-meta text-ink-2">
            A teardown script stops here.
            <code class="font-mono text-code">ontic keep status --wait</code>
            ends with 2 until nothing would be lost.
          </p>
          <.anyway
            :if={@machine && @anyway?}
            name={@name}
            lost={@here.lost}
            ticked={@ticked}
            busy={@busy}
            myself={@myself}
          />
          <div :if={not @anyway?} class="flex flex-wrap gap-2">
            <.button
              :if={@machine}
              id="teardown-anyway"
              intent={:secondary}
              size="sm"
              phx-click="anyway"
              phx-target={@myself}
              disabled={@busy != nil}
            >
              Retire anyway
            </.button>
            <.leave id="teardown-stop" myself={@myself} busy={@busy} label="Keep using it" />
          </div>
        <% :safe -> %>
          <div
            class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1"
            aria-live="polite"
          >
            <.lamp kind="done" variant={:text} size="body">Safe to tear down</.lamp>
            <span id="teardown-at" class="text-meta text-ink-2 tabular-nums">
              Checked at {Stamp.clock(@here.at)}
            </span>
          </div>
          <div id="teardown-kept" class="rounded-lg border border-line p-3">
            <h3 class="text-body-sm font-semibold text-ink">{@to} has all of it</h3>
            <dl class="mt-2 grid grid-cols-1 gap-1 text-meta">
              <div :for={{label, value} <- kept(@here)} class="flex justify-between gap-4">
                <dt class="text-graphite">{label}</dt>
                <dd class="text-end text-ink tabular-nums">{value}</dd>
              </div>
            </dl>
          </div>
          <.gone count={@here.gone} />
          <p :if={@here.kept.facts > 0} id="teardown-facts" class="text-meta text-graphite">
            Facts of no project are kept with the copies, but recall on {@to} does not find them.
          </p>
          <p id="teardown-not-kept" class="text-meta text-graphite">
            Settings, layout and read marks of {@name} are not kept.
          </p>
          <p class="text-meta text-graphite">
            Ontic looked at its own data, the conversations of your programs, and Git. Other files on {@name}, such as .env files, go with it. New work on {@name} ends this.
          </p>
          <div class="flex flex-wrap gap-2">
            <.button
              :if={@machine}
              id="teardown-retire"
              intent={:primary}
              size="sm"
              phx-click="retire"
              phx-target={@myself}
              disabled={@busy != nil}
            >
              {if @busy == "retire", do: "Looking once more", else: "Retire #{@name}"}
            </.button>
            <.leave id="teardown-stop" myself={@myself} busy={@busy} label="Keep using it" />
          </div>
          <.undo_words :if={@machine} name={@name} />
      <% end %>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :busy, :any, required: true
  attr :myself, :any, required: true

  defp leave(assigns) do
    ~H"""
    <div class="flex flex-wrap gap-2">
      <.button
        id={@id}
        intent={:secondary}
        size="sm"
        phx-click="stop"
        phx-target={@myself}
        disabled={@busy != nil}
      >
        {@label}
      </.button>
    </div>
    """
  end

  attr :name, :string, required: true

  defp undo_words(assigns) do
    ~H"""
    <p id="teardown-undo" class="text-meta text-graphite">
      Ontic switches the link to {@name} off. Nothing is deleted. Switch it on again under Instances to undo this.
    </p>
    """
  end

  attr :name, :string, required: true
  attr :lost, :list, required: true
  attr :ticked, :any, required: true
  attr :busy, :any, required: true
  attr :myself, :any, required: true

  defp anyway(assigns) do
    ~H"""
    <div id="teardown-confirm" class="grid grid-cols-1 gap-2 rounded-lg border border-line p-3">
      <h3 class="text-body-sm font-semibold text-ink">Retire it and lose these for good?</h3>
      <.input
        :for={line <- @lost}
        id={"teardown-tick-" <> line.id}
        name={"tick-" <> line.id}
        type="checkbox"
        label={line.words}
        checked={line.mark in @ticked}
        phx-click="tick"
        phx-value-id={line.id}
        phx-target={@myself}
        disabled={@busy != nil}
        class="shrink-0"
      />
      <div class="flex flex-wrap gap-2">
        <.button
          id="teardown-lose"
          intent={:irreversible}
          size="sm"
          phx-click="lose"
          phx-target={@myself}
          disabled={@busy != nil or not all_ticked?(%{lost: @lost}, @ticked)}
        >
          {if @busy == "retire", do: "Looking once more", else: "Retire and lose them"}
        </.button>
        <.button
          id="teardown-cancel"
          intent={:secondary}
          size="sm"
          phx-click="anyway"
          phx-target={@myself}
          disabled={@busy != nil}
        >
          Cancel
        </.button>
      </div>
      <.undo_words name={@name} />
    </div>
    """
  end

  attr :count, :integer, required: true

  defp gone(assigns) do
    ~H"""
    <p :if={@count > 0} id="teardown-gone" class="text-meta text-graphite">
      {if @count == 1,
        do: "1 file was already deleted here before it could be copied.",
        else: "#{@count} files were already deleted here before they could be copied."}
    </p>
    """
  end

  attr :line, :map, required: true
  attr :machine, :string, required: true
  attr :to, :string, required: true
  attr :left_out, :any, required: true
  attr :busy, :any, required: true
  attr :myself, :any, required: true

  defp lost(assigns) do
    assigns =
      assign(assigns,
        id: "teardown-" <> assigns.line.id,
        count: length(assigns.line.names),
        picked: Enum.count(assigns.line.names, &(&1 not in assigns.left_out)),
        unsaid?: unsaid?(assigns.line)
      )

    ~H"""
    <li id={@id} class="grid grid-cols-1 gap-2 py-3">
      <p class="text-body-sm break-words text-ink">
        {@line.words}{if @line.about == "antigravity",
          do: " Your pick counts for all of them on this machine."}
      </p>
      <ul
        :if={@unsaid?}
        id={@id <> "-names"}
        class="hidden grid-cols-1 gap-0.5 font-mono text-code break-all text-ink-2"
      >
        <%= if @line.fix == :copy and @to != "" do %>
          <li
            :for={{name, title, size, n} <- sized(@line)}
            class="font-sans break-normal wrap-anywhere"
          >
            <.input
              id={"#{@id}-folder-#{n}"}
              name={"folder-#{n}"}
              type="checkbox"
              label={"#{title}, #{String.replace(size(size), " ", "\u00A0")}"}
              checked={name not in @left_out}
              phx-click="folder"
              phx-value-name={name}
              phx-target={@myself}
              disabled={@busy != nil}
              class="shrink-0"
            />
          </li>
        <% else %>
          <li :for={name <- @line.names}>{name}</li>
        <% end %>
        <li :if={@line.note} id={@id <> "-note"} class="font-sans text-meta text-graphite">
          {@line.note}
        </li>
        <li :if={@line.more > 0} class="font-sans text-meta text-graphite">
          And {@line.more} more
        </li>
      </ul>
      <.field_error :if={is_binary(@line.push)}>{@line.push}</.field_error>
      <div
        :if={@line.fix || @unsaid?}
        class="flex flex-wrap items-center gap-2"
      >
        <.button
          :if={@line.fix == :push}
          id={@id <> "-push"}
          intent={:secondary}
          size="sm"
          phx-click="push"
          phx-value-id={@line.id}
          phx-target={@myself}
          disabled={@busy != nil or @line.push == :running}
        >
          {cond do
            @line.push == :running -> "Pushing"
            @count == 1 -> "Push it"
            @count == 2 -> "Push both"
            true -> "Push all #{@count}"
          end}
        </.button>
        <.button
          :for={{domain, label} <- [work: "Work", personal: "Personal"]}
          :if={@line.fix == :pick}
          id={"#{@id}-#{domain}"}
          intent={:secondary}
          size="sm"
          phx-click="pick"
          phx-value-id={@line.id}
          phx-value-domain={domain}
          phx-target={@myself}
          disabled={@busy != nil}
          aria-label={"They are #{label}"}
        >
          {label}
        </.button>
        <.button
          :if={@line.fix == :copy and @to != ""}
          id={@id <> "-copy"}
          intent={:secondary}
          size="sm"
          phx-click="copy"
          phx-value-id={@line.id}
          phx-target={@myself}
          disabled={@busy != nil or @picked == 0}
        >
          {cond do
            @picked < @count -> "Copy #{@picked} to #{@to}"
            @count == 1 -> "Copy it to #{@to}"
            true -> "Copy them to #{@to}"
          end}
        </.button>
        <%!-- Another domain opens the whole link, so it is done where the link says what that means. --%>
        <.button
          :if={@line.fix == :keep and @machine != nil}
          id={@id <> "-keep"}
          intent={:secondary}
          size="sm"
          phx-click="link-machine"
          phx-value-name={@machine}
        >
          Let {Ontic.Instances.name()} keep {String.capitalize(@line.about)} too
        </.button>
        <.button
          :if={@line.fix == :open}
          id={@id <> "-open"}
          intent={:secondary}
          size="sm"
          navigate={~p"/"}
          aria-label="Open it on Home"
        >
          Open
        </.button>
        <.disclosure_button
          :if={@unsaid?}
          id={@id <> "-all"}
          controls={@id <> "-names"}
          display="grid"
          show={if @count == 1, do: "Show it", else: "Show all #{@count + @line.more}"}
          hide="Hide"
          class={@line.fix == nil && "-ml-2"}
        />
      </div>
    </li>
    """
  end

  # By its title, or such as threads/tides--ID.
  defp sized(%{names: names, sizes: sizes, titles: titles}) do
    for {name, n} <- Enum.with_index(names) do
      title = Enum.at(titles, n) || name |> Path.split() |> Enum.take(-2) |> Path.join()
      {name, title, Enum.at(sizes, n, 0), n}
    end
  end

  # A name that the sentence does not say.
  defp unsaid?(%{words: words, names: names, more: more}),
    do: more > 0 or Enum.any?(names, &(not String.contains?(words, &1)))

  ## Words

  defp words([]), do: ""
  defp words([one]), do: one
  defp words(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  # Only the machine that keeps them knows how far it is, and "up to date" only when it is.
  defp copies(nil, %{to: []}), do: nil
  defp copies(nil, %{to: to}), do: "copies to #{words(to)}"

  defp copies(machine, here) do
    here_name = Ontic.Instances.name()
    to = "copies to #{words(if(here.to == [], do: [here_name], else: here.to))}"

    case Runner.standing(machine) do
      %{running?: true} -> to <> " · copying now"
      _still when here.state == :copying and here.left.files > 0 -> to <> " · copying now"
      _more when here.state in [:copying, :would_lose] -> to
      %{held: n} when n > 0 -> to <> " · #{n} #{if n == 1, do: "file", else: "files"} left out"
      %{at: %DateTime{} = at} -> to <> " · up to date #{Stamp.ago(at)}"
      _not_yet -> to
    end
  end

  defp left(%{left: %{files: 0, records: 0}, read: read}),
    do: "Checking the copies, #{size(read.done)} of #{size(read.bytes)} read"

  defp left(%{left: %{files: 0, records: n}}),
    do: "#{n} #{if n == 1, do: "record", else: "records"} left"

  defp left(%{left: left}),
    do: "#{left.files} #{if left.files == 1, do: "file", else: "files"} left, #{size(left.bytes)}"

  defp share(%{left: %{bytes: 0}, read: read}), do: 100 * read.done / read.bytes
  defp share(%{left: left, read: read}), do: 100 * max(read.bytes - left.bytes, 0) / read.bytes

  defp things(1), do: "1 thing would be lost"
  defp things(n), do: "#{n} things would be lost"

  defp kept(here) do
    [
      {"Conversations", here.kept.conversations},
      {"Artifacts", here.kept.artifacts},
      {"Size", size(here.read.bytes)},
      {"Usage", "Every turn"},
      {"Branches", "None only here"}
    ] ++ if(here.kept.facts > 0, do: [{"Facts of no project", here.kept.facts}], else: [])
  end

  defp size(bytes), do: MachineView.memory(bytes)
end
