defmodule OnticWeb.SetupPageLive do
  @moduledoc """
  /instances/:instance/setup/*page: a setup page of a linked machine, as that machine shows it, in
  a frame (ontic.web.shell.req.setup_page_frame). `OnticWeb.PeerUi` carries it.

  The frame tells when its socket goes and comes, where it stands, and which link leads out of it
  (assets/js/frame.js). This page says what is wrong, and keeps the frame with what was typed in it
  while the other machine is away. It takes the frame away at once when the owner has setup pages
  open in here no longer, and then leads to the page on that machine.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page_bar: 1]

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Safety.Switches
  alias OnticWeb.{LinkedEvals, LinkedSettings, LinkedSettingsLive, SetupPages}
  alias OnticWeb.ProjectLive.{Linked, Tabs}

  # How long a page that did not come waits before it asks again.
  @again_ms to_timeout(second: 5)

  @impl Phoenix.LiveView
  def mount(%{"instance" => name}, _session, socket) do
    if connected?(socket), do: Switches.subscribe()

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
  # the frame says so. `off?` is whether the owner has them open only there.
  defp look(%{assigns: %{machine: name}} = socket) do
    off? = not SetupPages.here?()
    why = SetupPages.why_not(name)
    assign(socket, off?: off?, known: why, why: why, shown?: why in [nil, :away])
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
        copy: copy(name, page, path),
        machines: machines(page)
      )
      |> project(page)

    {:noreply, if(is_binary(socket.assigns.why), do: turned_away(socket), else: socket)}
  end

  # The machines to choose from, on the pages that have the choice.
  defp machines(["evals"]), do: LinkedEvals.machines()
  defp machines([place | _rest]) when place in ~w(evals projects), do: []
  defp machines(_setting), do: LinkedSettings.machines()

  # The page here that shows the same, for a link that gets no frame and for an Ontic there without
  # this page. Most settings have none.
  defp copy(name, ["evals" | _rest], "/evals" <> rest), do: LinkedEvals.base(name) <> rest

  defp copy(name, ["projects", slug, "board"], _path),
    do: Remote.project_path(name, slug) <> "?tab=tickets&copy=true"

  defp copy(name, ["projects", slug, "backfill"], path) do
    step = with %{query: "" <> query} <- URI.parse(path), do: URI.decode_query(query)["step"]
    query = if step, do: %{step: step}, else: %{}
    query = Map.merge(query, %{tab: "backfill", copy: "true"})
    Remote.project_path(name, slug) <> "?" <> URI.encode_query(query)
  end

  defp copy(_name, _page, _path), do: nil

  defp turned_away(%{assigns: %{copy: nil}} = socket), do: assign(socket, shown?: false)
  defp turned_away(socket), do: to_copy(socket)

  # The Board of a project that this machine has too leads to the page here, which looks like
  # nothing happened.
  defp to_copy(
         %{assigns: %{project: %{tab: "tickets", here: own}, why: why, machine: name}} = socket
       )
       when own != nil do
    words = if is_binary(why), do: why, else: "Update #{name} to open its board here."
    socket |> put_flash(:error, words) |> push_navigate(to: socket.assigns.copy)
  end

  defp to_copy(socket), do: push_navigate(socket, to: socket.assigns.copy)

  # What stands above a tab of a project there: its name, whose it is and its other tabs. Those of
  # a project that this machine has too open the page here, so it gets no tabs.
  defp project(%{assigns: %{machine: name}} = socket, ["projects", slug, page]) do
    here = Linked.here([{name, slug}])[{name, slug}]
    tab = if page == "backfill", do: "backfill", else: "tickets"

    socket
    |> assign(
      project: %{
        slug: slug,
        name: Linked.name(name, slug),
        tab: tab,
        word: if(tab == "backfill", do: "backfill", else: "board"),
        here: here,
        tabs: [],
        gone?: false
      }
    )
    |> read_project()
  end

  defp project(socket, _page), do: assign(socket, project: nil)

  defp read_project(%{assigns: %{machine: name, project: %{slug: slug, here: nil}}} = socket) do
    if connected?(socket),
      do: start_async(socket, :project, fn -> Remote.get_project(name, slug) end),
      else: socket
  end

  defp read_project(socket), do: socket

  @impl Phoenix.LiveView
  def handle_event("pick-machine", %{"machine" => name}, %{assigns: %{evals: []}} = socket),
    do: {:noreply, push_navigate(socket, to: LinkedEvals.way(if(name != "", do: name)))}

  def handle_event("pick-machine", %{"machine" => machine}, socket),
    do: {:noreply, push_navigate(socket, to: LinkedSettingsLive.path(machine))}

  def handle_event("retry", _params, socket), do: {:noreply, retry(socket)}

  # A frame that is gone can still have said something.
  def handle_event("frame", _late, %{assigns: %{shown?: false}} = socket), do: {:noreply, socket}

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
  def handle_async(:project, {:ok, {:ok, read}}, %{assigns: %{project: %{} = project}} = socket) do
    %{machine: name} = socket.assigns
    tabs = Linked.tabs(name, project.slug, read)
    {:noreply, assign(socket, project: %{project | name: read["name"], tabs: tabs})}
  end

  # The frame says so.
  def handle_async(:project, {:ok, {:error, :not_found}}, %{assigns: %{project: %{}}} = socket),
    do: {:noreply, update(socket, :project, &%{&1 | gone?: true})}

  def handle_async(:project, _none, socket), do: {:noreply, socket}

  # What was asked before the owner turned them off opens nothing.
  def handle_async(what, _late, %{assigns: %{off?: true}} = socket) when what in [:ask, :retry],
    do: {:noreply, socket}

  def handle_async(:ask, {:ok, {:refused, why}}, socket),
    do: {:noreply, socket |> assign(why: why) |> turned_away()}

  def handle_async(:ask, _here_or_away, %{assigns: %{shown?: true}} = socket),
    do: {:noreply, socket}

  # It shows its pages and not this one, which its Ontic may not have yet.
  def handle_async(:ask, {:ok, :ok}, %{assigns: %{copy: copy}} = socket) when copy != nil,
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

  def handle_info({:safety_switched, :setup_pages, false}, socket),
    do: {:noreply, socket |> look() |> turned_away()}

  def handle_info({:safety_switched, :setup_pages, true}, socket),
    do: {:noreply, socket |> assign(off?: false) |> retry()}

  def handle_info(:retry, %{assigns: %{shown?: false}} = socket), do: {:noreply, retry(socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  defp open(socket),
    do: socket |> update(:frame, &(&1 + 1)) |> assign(known: nil, why: nil, shown?: true)

  defp title(crumbs), do: List.last(crumbs).label

  defp frame_title(%{project: %{name: name, word: word}, machine: machine}),
    do: "#{String.capitalize(word)} of #{name} on #{machine}"

  defp frame_title(%{crumbs: crumbs, machine: machine}), do: "#{title(crumbs)} of #{machine}"

  # The other tabs of a project are on another page than this one.
  defp page({:page, _path} = page), do: page
  defp page(path), do: {:page, path}

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns =
      assign(assigns, :there, assigns.off? && SetupPages.there(assigns.machine, assigns.path))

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
          <div :if={@project && !@project.gone?} id="setup-page-head">
            <h1 class="text-title font-semibold text-ink wrap-anywhere">
              {@project.name} on {@machine}
            </h1>
            <p id="setup-page-project" class="mb-2 text-body-sm text-graphite wrap-anywhere">
              This is the {@project.word} on {@machine}, and what you change here changes {@machine}.
              <span :if={@project.here}>
                This machine has the project too.
                <.link
                  id="setup-page-own"
                  navigate={~p"/projects/#{@project.here}?#{%{tab: @project.tab}}"}
                  class="underline underline-offset-2 hover:text-ink"
                >
                  Open the {@project.word} here
                </.link>
              </span>
            </p>
            <Tabs.strip
              :if={@project.tabs != []}
              tab={@project.tab}
              tabs={for {key, label, icon, path} <- @project.tabs, do: {key, label, icon, page(path)}}
            />
          </div>
          <p :if={@evals not in [nil, []]} id="setup-page-where" class="mb-3 text-meta text-graphite">
            This is on {@machine}.
            <.link
              navigate={~p"/instances?#{%{item: @machine}}"}
              class="underline underline-offset-2 hover:text-ink"
            >
              Open {@machine}
            </.link>
          </p>
          <%!-- The links of that machine name others, which a frame does not show. --%>
          <.link
            :if={@settings? and @more?}
            id="setup-page-more"
            navigate={~p"/instances/#{@machine}/settings"}
            class="mb-3 inline-flex min-h-(--o-hit) items-center gap-1 text-body-sm font-semibold text-ink hover:underline"
          >
            More settings of {@machine}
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
        <.empty_state :if={!@shown?} id="setup-page-none" icon="hero-server-stack" class="grid-cols-1">
          {if @why == :away, do: "#{@machine} does not answer.", else: @why}
          <span :if={@off? and !@there}>Open it on {@machine}.</span>
          <:action :if={!@off?}>
            <.button id="setup-page-retry" phx-click="retry">Try again</.button>
          </:action>
          <:action :if={@there}>
            <.button id="setup-page-there" href={@there} target="_blank" rel="noopener noreferrer">
              Open in a new tab
            </.button>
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
            <iframe src={@src} title={frame_title(assigns)} class="size-full border-0"></iframe>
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
