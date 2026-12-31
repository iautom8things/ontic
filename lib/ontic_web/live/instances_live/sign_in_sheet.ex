defmodule OnticWeb.InstancesLive.SignInSheet do
  @moduledoc """
  The sheet that signs in to a login of an agent, on this machine or, with `machine`, on a linked
  one (ontic.platform.sign_ins). With `profile` it is that login, else it makes one first.

  It shows the program's link and its code, or takes the code that the browser shows. That one is a
  secret: it stays in the browser until it is sent, its field is empty from then on, and no assign
  and no log holds it. The sign-in goes on without the sheet, and a sheet that opens again shows
  where it stands. It tells the page `{:sign_in, :closed | :done}`.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.{SignIns, Stamp}
  alias OnticWeb.LinkedSignIns

  @look_ms to_timeout(second: 2)

  @impl Phoenix.LiveComponent
  def update(_assigns, %{assigns: %{view: _open}} = socket), do: {:ok, socket}

  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(
       machine: assigns[:machine],
       program: assigns.program,
       profile: assigns[:profile],
       signed_in?: assigns[:signed_in?] != false,
       name: assigns[:name] || "",
       view: nil,
       errors: %{},
       busy?: false,
       sent: 0
     )
     |> look()}
  end

  @impl Phoenix.LiveComponent
  def handle_event("pick-program", %{"program" => name}, socket) do
    program = Enum.find(socket.assigns.view.makes, &(to_string(&1) == name))
    {:noreply, assign(socket, program: program || socket.assigns.program, errors: %{})}
  end

  def handle_event("type-name", %{"name" => name}, socket) when is_binary(name),
    do: {:noreply, assign(socket, name: String.slice(name, 0, 64), errors: %{})}

  def handle_event("make", %{"name" => name}, socket) when is_binary(name) do
    name = String.trim(name)
    params = %{"set" => "make", "program" => socket.assigns.program, "profile" => name}
    {:noreply, socket |> assign(name: name) |> step(params)}
  end

  def handle_event("start", _params, %{assigns: %{program: program, profile: profile}} = socket) do
    {program, profile} =
      case socket.assigns.view do
        %{sign_in: %{program: program, profile: profile}} -> {program, profile}
        _none -> {program, profile}
      end

    {:noreply, step(socket, %{"set" => "start", "program" => program, "profile" => profile})}
  end

  def handle_event("send-code", %{"sign_in" => %{"code_token" => code}}, socket) do
    case socket.assigns do
      %{busy?: false, view: %{sign_in: %{id: id, state: :open}}} ->
        params = %{"set" => "code", "id" => id, "code_token" => code}
        {:noreply, socket |> update(:sent, &(&1 + 1)) |> step(params)}

      _over ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel-sign-in", %{"id" => id}, socket),
    do: {:noreply, step(socket, %{"set" => "cancel", "id" => id})}

  def handle_event("close", _params, socket) do
    send(self(), {:sign_in, :closed})
    {:noreply, socket}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # One tap goes out at a time, and none twice.
  defp step(%{assigns: %{busy?: true}} = socket, _params), do: socket

  defp step(%{assigns: %{machine: machine}} = socket, params) do
    socket
    |> assign(busy?: true, errors: %{})
    |> start_async(:tap, fn -> LinkedSignIns.ask(machine, params) end)
  end

  defp look(%{assigns: %{machine: machine, view: view} = assigns} = socket) do
    params = %{"set" => "look", "program" => assigns.program, "profile" => assigns.profile}

    start_async(socket, :look, fn ->
      if view, do: Process.sleep(@look_ms)
      LinkedSignIns.ask(machine, params)
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:look, {:ok, {:ok, view}}, socket), do: {:noreply, show(socket, view)}

  # The first answer has to come. After that the sign-in goes on there, and a miss is asked again.
  def handle_async(:look, {:ok, {:error, errors}}, %{assigns: %{view: nil}} = socket),
    do: {:noreply, assign(socket, errors: errors)}

  def handle_async(:look, _failed, socket), do: {:noreply, look(socket)}

  def handle_async(:tap, {:ok, {:ok, view}}, socket) do
    # An answer to a tap does not say again what happens to the old login.
    old_login = socket.assigns.view.old_login
    {:noreply, socket |> assign(busy?: false) |> show(%{view | old_login: old_login})}
  end

  def handle_async(:tap, {:ok, {:error, errors}}, socket),
    do: {:noreply, assign(socket, busy?: false, errors: errors)}

  def handle_async(:tap, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy?: false, errors: %{base: "That went wrong. Try again."})}

  defp show(socket, view) do
    was_open? = LinkedSignIns.open?((socket.assigns.view || %{sign_in: nil}).sign_in)
    view = %{view | sign_in: LinkedSignIns.fresh(view.sign_in)}
    if was_open? and match?(%{state: :done}, view.sign_in), do: send(self(), {:sign_in, :done})
    socket = assign(socket, view: view)
    if LinkedSignIns.open?(view.sign_in), do: look(socket), else: socket
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    sign_in = assigns.view && ours(assigns.view.sign_in, assigns)
    program = if sign_in, do: sign_in.program, else: assigns.program
    profile = if sign_in, do: sign_in.profile, else: assigns.profile

    assigns =
      assign(assigns,
        sign_in: sign_in,
        label: SignIns.label(program),
        shown_program: program,
        shown_profile: profile
      )

    ~H"""
    <div>
      <.sheet
        id="sign-in-sheet"
        desk={:drawer}
        close={JS.push("close", target: @myself)}
        pad={false}
        role="dialog"
        aria-labelledby="sign-in-title"
      >
        <div class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-2 pb-safe-sheet desk:pt-3.5 desk:pb-4">
          <header class="flex items-center justify-between gap-2">
            <h2 id="sign-in-title" class="min-w-0 text-title font-semibold break-words text-ink">
              {if @shown_profile, do: "Sign in to " <> @label, else: "Add a login"}
            </h2>
            <.icon_button
              id="sign-in-close"
              icon="hero-x-mark-mini"
              label="Close"
              size="sm"
              phx-click={JS.push("close", target: @myself)}
            />
          </header>
          <p :if={@shown_profile} id="sign-in-who" class="text-body-sm wrap-anywhere text-ink-2">
            Profile {@shown_profile}{if @machine, do: " on " <> @machine}
          </p>
          <p :if={!@shown_profile and @machine != nil} class="text-body-sm text-ink-2">
            It is made on {@machine}.
          </p>
          <div :if={@errors[:base]} id="sign-in-error" role="alert">
            <.field_error>{@errors[:base]}</.field_error>
          </div>
          <%= cond do %>
            <% @view == nil -> %>
              <p :if={@errors == %{}} class="flex items-center gap-2 text-meta text-graphite">
                <.spinner size="sm" /> Looking
              </p>
            <% @sign_in -> %>
              <div id="sign-in-steps" aria-live="polite" class="grid grid-cols-1 gap-4">
                <.steps {assigns} />
              </div>
            <% @profile -> %>
              <p class="text-body-sm text-pretty text-ink-2">
                {first_words(@program, @label)}
              </p>
              <p
                :if={@signed_in? and @view.old_login != :stays}
                id="sign-in-old-login"
                class="text-body-sm text-pretty text-stuck-ink"
              >
                {old_words(@view.old_login, @label)}
              </p>
              <.button
                id="sign-in-start"
                intent={:primary}
                phx-click="start"
                phx-target={@myself}
                disabled={@busy?}
                class="justify-self-start"
              >
                {if @signed_in?, do: "Sign in again", else: "Sign in"}
              </.button>
            <% @view.makes == [] -> %>
              <p id="sign-in-no-manager" class="text-body-sm text-pretty text-ink-2">
                There is no profile manager, so only the logins that are there can be signed in.
              </p>
            <% true -> %>
              <.new_login {assigns} />
          <% end %>
        </div>
      </.sheet>
    </div>
    """
  end

  # One that ended shows only in the sheet of its own login, or in the one that made it.
  defp ours(%{state: state} = sign_in, %{program: program, profile: profile, name: name})
       when state in [:done, :failed] do
    if sign_in.program == program and sign_in.profile in [profile, name], do: sign_in
  end

  defp ours(sign_in, _assigns), do: sign_in

  defp first_words(program, _label) when program in [:claude, :antigravity],
    do: "You get a link for your browser. It shows a code at the end, which you paste here."

  defp first_words(_program, label),
    do:
      "You get a link and a code for your browser. #{label} waits until you have typed it there."

  defp old_words(:goes_first, label),
    do: "#{label} signs this login out first. Until you are done, no session can use it."

  defp old_words(:may_go, label),
    do:
      "#{label} may drop the login that is there at once. If you stop halfway, " <>
        "no session can use it until it is signed in again."

  defp new_login(assigns) do
    ~H"""
    <.segmented
      id="sign-in-program"
      label="Program"
      value={@program}
      name="program"
      on_pick="pick-program"
      phx-target={@myself}
      wrap
      options={for h <- @view.makes, do: %{value: h, label: SignIns.label(h), harness: h}}
    />
    <.form
      for={%{}}
      id="sign-in-make"
      phx-change="type-name"
      phx-submit="make"
      phx-target={@myself}
      class="grid grid-cols-1 gap-4"
    >
      <.input
        id="sign-in-name"
        name="name"
        value={@name}
        label="Profile name"
        autocomplete="off"
        autocapitalize="none"
        spellcheck="false"
        placeholder="work2"
        errors={List.wrap(@errors[:name])}
      />
      <.button
        id="sign-in-make-start"
        type="submit"
        intent={:primary}
        disabled={@busy?}
        class="justify-self-start"
      >
        {if @busy?, do: "Making it", else: "Make it and sign in"}
      </.button>
    </.form>
    """
  end

  defp steps(assigns) do
    ~H"""
    <%= case @sign_in.state do %>
      <% :starting -> %>
        <p class="flex items-center gap-2 text-meta text-graphite">
          <.spinner size="sm" /> Getting a link from {@label}
        </p>
        <.cancel id="sign-in" sign_in={@sign_in} busy?={@busy?} target={@myself} />
      <% :open -> %>
        <.open_link id="sign-in" sign_in={@sign_in} label={@label} busy?={@busy?} target={@myself} />
        <.form
          :if={@sign_in.asks_code?}
          for={%{}}
          id="sign-in-code-form"
          phx-submit="send-code"
          phx-target={@myself}
          autocomplete="off"
          class="grid grid-cols-1 gap-2"
        >
          <%!-- A new id empties it: what was sent does not stay on the page. --%>
          <div id={"sign-in-code-#{@sent}"} phx-update="ignore">
            <.input
              id={"sign-in-code-token-#{@sent}"}
              type="password"
              name="sign_in[code_token]"
              value=""
              label="Code from the browser"
              autocomplete="off"
              autocapitalize="none"
              spellcheck="false"
            />
          </div>
          <.field_error :if={@errors[:code] || @sign_in.why}>
            {@errors[:code] || @sign_in.why}
          </.field_error>
          <.button
            id="sign-in-code-send"
            type="submit"
            intent={:primary}
            disabled={@busy?}
            class="justify-self-start"
          >
            Send code
          </.button>
        </.form>
      <% :checking -> %>
        <p class="flex items-center gap-2 text-meta text-graphite">
          <.spinner size="sm" /> {@label} checks the code
        </p>
        <.cancel id="sign-in" sign_in={@sign_in} busy?={@busy?} target={@myself} />
      <% :done -> %>
        <.lamp id="sign-in-done" kind="live" variant={:text}>{@sign_in.profile} is signed in</.lamp>
        <p :if={@sign_in.counts_as} id="sign-in-counts" class="text-body-sm text-pretty text-ink-2">
          {counts_words(@sign_in.counts_as)}
        </p>
      <% :failed -> %>
        <.field_error>{@sign_in.why || "The sign-in did not work. Try again."}</.field_error>
        <.button
          id="sign-in-start"
          intent={:secondary}
          phx-click="start"
          phx-target={@myself}
          disabled={@busy?}
          class="justify-self-start"
        >
          Try again
        </.button>
    <% end %>
    """
  end

  defp counts_words(:work), do: "Nobody marked it, so it counts as work and can be used at once."

  defp counts_words(:nothing),
    do: "Nothing starts on it until you say whether it is for work or personal."

  @doc "The link and the one-time code of a sign-in that waits for the owner, with Cancel."
  attr :id, :string, required: true, doc: "prefixes the ids"
  attr :sign_in, :map, required: true
  attr :label, :string, required: true
  attr :busy?, :boolean, required: true
  attr :target, :any, required: true

  def open_link(assigns) do
    ~H"""
    <div class="grid grid-cols-1 gap-2">
      <p class="text-meta text-pretty text-graphite">
        <%= if @sign_in.code do %>
          Open {@label}, sign in to the account you want and type this code there.
        <% else %>
          Open {@label}, sign in to the account you want and copy the code it shows.
        <% end %>
        This ends at {Stamp.clock(@sign_in.ends_at)}.
      </p>
      <div :if={@sign_in.code} class="flex flex-wrap items-center gap-2">
        <code id={@id <> "-code"} class="font-mono text-title font-semibold text-ink">
          {@sign_in.code}
        </code>
        <.button
          id={@id <> "-code-copy"}
          type="button"
          intent={:secondary}
          size="sm"
          data-copy={@sign_in.code}
        >
          <.icon name="hero-document-duplicate-micro" class="size-3.5" />
          <span data-copy-label>Copy</span>
        </.button>
      </div>
      <div class="flex flex-wrap gap-2">
        <.button
          id={@id <> "-open"}
          intent={if @sign_in.code, do: :primary, else: :secondary}
          size="sm"
          href={@sign_in.url}
          target="_blank"
          rel="noopener noreferrer"
        >
          Open {@label} <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
        </.button>
        <.cancel id={@id} sign_in={@sign_in} busy?={@busy?} target={@target} />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :sign_in, :map, required: true
  attr :busy?, :boolean, required: true
  attr :target, :any, required: true

  def cancel(assigns) do
    ~H"""
    <.button
      id={@id <> "-cancel"}
      type="button"
      intent={:tertiary}
      size="sm"
      phx-click="cancel-sign-in"
      phx-value-id={@sign_in.id}
      phx-target={@target}
      disabled={@busy?}
      class="justify-self-start"
    >
      Cancel
    </.button>
    """
  end
end
