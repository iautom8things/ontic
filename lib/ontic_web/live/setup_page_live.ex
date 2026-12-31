defmodule OnticWeb.SetupPageLive do
  @moduledoc """
  /instances/:instance/setup/*page: a setup page of a linked machine, as that machine shows it, in
  a frame (ontic.web.shell.req.setup_page_frame). `OnticWeb.PeerUi` carries it.

  The frame tells when its socket goes and comes, where it stands, and which link leads out of it
  (assets/js/frame.js). This page says what is wrong, and keeps the frame with what was typed in it
  while the other machine is away.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page_bar: 1]

  alias Ontic.Fleet.{Remote, Store}
  alias OnticWeb.{LinkedEvals, LinkedSettings, LinkedSettingsLive, SetupPages}

  # How long a page that did not come waits before it asks again.
  @again_ms to_timeout(second: 5)

  @impl Phoenix.LiveView
  def mount(%{"instance" => name}, _session, socket) do
    {:ok,
     socket
     |> assign(
       machine: name,
       more?: name |> Store.get() |> Remote.can?("settings"),
       frame: 0,
       timer: nil
     )
     |> look()}
  end

  # `shown?` is whether there is a frame, `why` what stands in the way, and `known` what this
  # machine knew when it looked. A machine that is away gets its frame too: after a sleep of the
  # laptop this page starts anew, and what was typed in the frame must stay. With nothing to show
  # the frame says so.
  defp look(%{assigns: %{machine: name}} = socket) do
    why = SetupPages.why_not(name)
    assign(socket, known: why, why: why, shown?: why in [nil, :away])
  end

  @impl Phoenix.LiveView
  # The frame moves by itself and this page follows, so a new `src` counts for the next frame alone.
  def handle_params(%{"page" => page}, uri, %{assigns: %{machine: name}} = socket) do
    query = if query = URI.parse(uri).query, do: "?" <> query, else: ""
    path = "/" <> Enum.map_join(page, "/", &URI.encode/1) <> query

    socket =
      assign(socket,
        path: path,
        src: "/peer-ui/" <> URI.encode(name) <> path,
        settings?: page == ["settings"],
        evals: with(["evals" | rest] <- page, do: rest, else: (_other -> nil)),
        machines: machines(page)
      )

    {:noreply, if(is_binary(socket.assigns.why), do: turned_away(socket), else: socket)}
  end

  # The machines to choose from, on the pages that have the choice.
  defp machines(["evals"]), do: LinkedEvals.machines()
  defp machines(["evals" | _rest]), do: []
  defp machines(_setting), do: LinkedSettings.machines()

  # Evals has pages here for a link that gets no frame, and for an Ontic there without this one.
  defp turned_away(%{assigns: %{evals: nil}} = socket), do: assign(socket, shown?: false)
  defp turned_away(socket), do: to_copy(socket)

  defp to_copy(%{assigns: %{machine: name, path: "/evals" <> rest}} = socket),
    do: push_navigate(socket, to: LinkedEvals.base(name) <> rest)

  @impl Phoenix.LiveView
  def handle_event("pick-machine", %{"machine" => name}, %{assigns: %{evals: []}} = socket),
    do: {:noreply, push_navigate(socket, to: LinkedEvals.way(if(name != "", do: name)))}

  def handle_event("pick-machine", %{"machine" => machine}, socket),
    do: {:noreply, push_navigate(socket, to: LinkedSettingsLive.path(machine))}

  def handle_event("retry", _params, socket), do: {:noreply, retry(socket)}

  def handle_event("frame", %{"live" => true}, socket), do: {:noreply, assign(socket, why: nil)}

  # It connects again by itself. Only when that machine refuses is there nothing to wait for.
  def handle_event("frame", %{"live" => false}, socket),
    do: {:noreply, socket |> assign(why: :away) |> ask()}

  # What came is no page. It asks again until that machine shows one.
  def handle_event("frame", %{"empty" => true}, socket),
    do: {:noreply, socket |> assign(why: :away, shown?: false) |> ask()}

  def handle_event("frame", %{"at" => "/" <> _ = at}, %{assigns: %{machine: name}} = socket) do
    uri = URI.parse(at)
    page = String.split(uri.path, "/", trim: true)
    query = if uri.query, do: "?" <> uri.query, else: ""
    to = ~p"/instances/#{name}/setup/#{page}" <> query
    {:noreply, push_patch(socket, to: to, replace: true)}
  end

  def handle_event("frame", %{"leave" => "/" <> _ = path}, %{assigns: %{machine: name}} = socket) do
    case SetupPages.where(name, path) do
      nil -> {:noreply, put_flash(socket, :error, "This opens on #{name}.")}
      to -> {:noreply, push_navigate(socket, to: to)}
    end
  end

  def handle_event("frame", _other, socket), do: {:noreply, socket}

  defp ask(%{assigns: %{machine: name}} = socket),
    do: start_async(socket, :ask, fn -> SetupPages.ask(name) end)

  defp retry(%{assigns: %{machine: name}} = socket),
    do: start_async(socket, :retry, fn -> SetupPages.ask(name) end)

  defp later(socket) do
    if timer = socket.assigns.timer, do: Process.cancel_timer(timer)
    assign(socket, timer: Process.send_after(self(), :retry, @again_ms))
  end

  @impl Phoenix.LiveView
  def handle_async(:ask, {:ok, {:refused, why}}, socket),
    do: {:noreply, socket |> assign(why: why) |> turned_away()}

  def handle_async(:ask, _here_or_away, %{assigns: %{shown?: true}} = socket),
    do: {:noreply, socket}

  # It shows its pages and not this one, which its Ontic may not have yet.
  def handle_async(:ask, {:ok, :ok}, %{assigns: %{evals: rest}} = socket) when is_list(rest),
    do: {:noreply, to_copy(socket)}

  # Its settings lead on.
  def handle_async(:ask, {:ok, :ok}, %{assigns: %{machine: name, settings?: false}} = socket),
    do: {:noreply, push_navigate(socket, to: ~p"/instances/#{name}/setup/settings")}

  def handle_async(:ask, _here_or_away, socket), do: {:noreply, later(socket)}

  # Its answer counts for more than its last snapshot.
  def handle_async(:retry, {:ok, :ok}, socket), do: {:noreply, open(socket)}

  def handle_async(:retry, {:ok, {:refused, why}}, socket),
    do: {:noreply, socket |> assign(why: why) |> turned_away()}

  def handle_async(:retry, _away, socket), do: {:noreply, socket |> assign(why: :away) |> later()}

  @impl Phoenix.LiveView
  # A page that never came is tried again once that machine is back. One that is there connects by
  # itself, with what was typed.
  def handle_info(:fleet_refreshed, %{assigns: %{machine: name, known: known}} = socket) do
    case SetupPages.why_not(name) do
      ^known -> {:noreply, socket}
      nil when not socket.assigns.shown? -> {:noreply, open(socket)}
      why -> {:noreply, assign(socket, known: why)}
    end
  end

  def handle_info(:retry, %{assigns: %{shown?: false}} = socket), do: {:noreply, retry(socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  defp open(socket),
    do: socket |> update(:frame, &(&1 + 1)) |> assign(known: nil, why: nil, shown?: true)

  defp title(crumbs), do: List.last(crumbs).label

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <div
        id="setup-page"
        phx-hook="LeaveGuard"
        data-leave="Leave and lose what you typed?"
        class="flex h-full flex-col"
      >
        <.page_bar
          title={title(@crumbs)}
          crumbs={@crumbs}
          back={if @settings?, do: %{label: "Settings", path: ~p"/settings"}}
          pull={false}
        />
        <div class="shrink-0 px-4 pt-4 desk:px-14 desk:pt-6">
          <LinkedSettingsLive.machine_choice machines={@machines} machine={@machine} />
          <p :if={@evals not in [nil, []]} id="setup-page-where" class="mb-3 text-meta text-graphite">
            This is on {@machine}.
            <.link
              navigate={~p"/instances?#{%{item: @machine}}"}
              class="underline underline-offset-2 hover:text-ink"
            >
              Open {@machine}
            </.link>
          </p>
          <%!-- These are tabs of Instances there and not in the frame yet. --%>
          <.link
            :if={@settings? and @more?}
            id="setup-page-more"
            navigate={~p"/instances/#{@machine}/settings"}
            class="mb-3 inline-flex min-h-(--o-hit) items-center gap-1 text-body-sm font-semibold text-ink hover:underline"
          >
            Programs, logins, MCP servers and GitHub accounts
            <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
          </.link>
          <p
            :if={@shown? and @why == :away}
            id="setup-page-away"
            role="status"
            class="mb-3 flex items-center gap-2 text-body-sm text-ink-2"
          >
            <.spinner size="sm" /> {@machine} does not answer. It opens again by itself.
          </p>
        </div>
        <.empty_state :if={!@shown?} id="setup-page-none" icon="hero-server-stack">
          {if @why == :away, do: "#{@machine} does not answer.", else: @why}
          <:action>
            <.button id="setup-page-retry" phx-click="retry">Try again</.button>
          </:action>
        </.empty_state>
        <div
          :if={@shown?}
          id={"setup-frame-#{@frame}"}
          phx-hook=".SetupFrame"
          inert={@why == :away}
          class={["min-h-0 flex-1 transition-opacity", @why == :away && "opacity-50"]}
        >
          <div id={"setup-frame-#{@frame}-kept"} phx-update="ignore" class="h-full">
            <iframe src={@src} title={"#{title(@crumbs)} of #{@machine}"} class="size-full border-0">
            </iframe>
          </div>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SetupFrame">
        // A drop shorter than this is not worth a word.
        const GRACE = 800
        export default {
          mounted() {
            const frame = this.el.querySelector("iframe")
            // Every page of the other machine names its prefix. Anything else is a refusal.
            const look = () => {
              const page = frame.contentDocument
              if (page?.URL !== "about:blank" && !page?.querySelector("meta[name='prefix']")) this.state({empty: true})
            }
            frame.addEventListener("load", look)
            // It can have loaded before this page was live.
            if (frame.contentDocument?.readyState === "complete") look()
            this.el.addEventListener("ontic:frame", ({detail}) => {
              if (!("live" in detail)) return this.say(detail)
              clearTimeout(this.drop)
              if (detail.live) this.state({live: true})
              else this.drop = setTimeout(() => this.state({live: false}), GRACE)
            })
          },
          // This page can lose its own socket too, and then hears of the state later.
          state(now) { this.now = now; this.say(now) },
          say(detail) { this.pushEvent("frame", detail).catch(() => {}) },
          reconnected() { if (this.now) this.say(this.now) },
          destroyed() { clearTimeout(this.drop) },
        }
      </script>
    </Layouts.app>
    """
  end
end
