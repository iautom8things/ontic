defmodule OnticWeb.Layouts do
  @moduledoc """
  The root layout and the shell layout every page in `live_session :ontic`
  renders (`app/1`). The root layout paints first from
  `style#ontic-look-boot` and writes data-theme from the theme cookie, so
  the first paint has the right look and theme with no inline script.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents

  alias Ontic.Look.Cache

  embed_templates "layouts/*"

  @doc """
  The shell around a page: the look's style element, the rail, the top
  stack, main, the phone tab bar and More sheet, Annotate page
  (`OnticWeb.PageSnap`) and the toasts, with the
  page's own in the `toast` slot.

  The top stack (#top-stack) holds the reconnect and default-look banners
  above main, outside its scroll, so a banner takes the top slot and pushes
  the page's sticky header down instead of covering it (docs/design/STYLE.md,
  Placement). On a touch screen it pads by the status bar, and the shell pads by
  the side insets in landscape; the Mac app's window takes neither (docs/design/STYLE.md, Phone shell). The toasts (`Surfaces.toasts/1`) come last, on the top layer
  over every scrim and sheet. `dock` names what sits at the bottom of the
  page: on the phone the toasts sit under the page's header; on the desk they sit
  at the bottom with the default `:tabbar`, and with `:composer` or `:save_bar`
  above the page's own dock, marked `data-band="bottom"`, so a toast
  never covers the composer, its ask pill or a save button.

  ## Examples

      <Layouts.app flash={@flash} look={@look} nav_active={@nav_active} current_path={@current_path}>
        <h1>Content</h1>
      </Layouts.app>
  """
  attr :flash, :map, required: true
  attr :look, :map, required: true, doc: "the Look hook's @look"
  attr :nav_active, :any, default: nil, doc: "the Shell hook's @nav_active"
  attr :current_path, :string, default: "/", doc: "the Shell hook's @current_path"
  attr :waiting, :integer, default: 0
  attr :chords, :list, default: nil

  attr :thread, :map,
    default: nil,
    doc: "the open thread, whose actions the page's right-click menu has"

  attr :dock, :atom,
    default: :tabbar,
    values: [:tabbar, :composer, :save_bar],
    doc: "what sits at the bottom of the page, which the toasts stand above"

  attr :bench, :boolean,
    default: false,
    doc:
      "whether something stands at the thread's right, for the first paint (OnticWeb.UpdateButton)"

  attr :threads, :any,
    default: nil,
    doc:
      "the rail's thread rows by group; nil reads them (OnticWeb.Live.Shell.threads/0), false draws none"

  slot :inner_block, required: true
  slot :overlays
  slot :toast, doc: "a page's own toasts, rendered in #toasts with the flash"

  def app(assigns), do: if(OnticWeb.Paths.framed?(), do: framed(assigns), else: shell(assigns))

  # The page alone: the Ontic around the frame has the rail, search and the sheets
  # (ontic.decision.peer_ui_embed).
  defp framed(assigns) do
    ~H"""
    <.look_style look={@look} />
    <span id="push-aside" phx-hook="PushAside" hidden></span>
    <span id="frame-link" phx-hook="FrameLink" hidden></span>
    <main id="main" class="o-page relative h-dvh overflow-auto bg-canvas">
      {render_slot(@inner_block)}
    </main>
    <div id="page-overlays" class="contents">{render_slot(@overlays)}</div>
    <.toasts flash={@flash} look_toast={@look.toast} dock={@dock}>{render_slot(@toast)}</.toasts>
    """
  end

  defp shell(assigns) do
    ~H"""
    <.look_style look={@look} />
    <%!-- First, so it is there before a hook of the page pushes (assets/js/push_aside.js). --%>
    <span id="push-aside" phx-hook="PushAside" hidden></span>
    <div id="shell" data-bench={@bench} class="flex h-dvh touch:px-safe">
      <.rail
        nav_active={@nav_active}
        look_version={@look.version}
        waiting={@waiting}
        threads={@threads}
      />
      <div id="page-column" class="relative flex min-h-0 min-w-0 flex-1 flex-col bg-canvas">
        <div id="top-stack" data-band="top" class="shrink-0 bg-canvas touch:pt-safe">
          <.reconnect_banner />
          <.default_look_banner :if={@look.default?} current_path={@current_path} />
          <.comeback_bar />
        </div>
        <%!-- It stands over main's top left corner, so it is in one place on every page. --%>
        <div class="relative h-0">
          <.sidebar_button waiting={@waiting} />
        </div>
        <main
          id="main"
          class={[
            "relative min-h-0 min-w-0 flex-1 overflow-auto overscroll-y-contain",
            not thread?(@nav_active) && "o-page max-desk:pb-safe-tabbar"
          ]}
        >
          {render_slot(@inner_block)}
          <div id="ink" class="ink" phx-update="ignore" data-snap-ui></div>
        </main>
        <.live_component
          module={OnticWeb.UpdateButton}
          id={OnticWeb.UpdateButton.id(:desk)}
          place={:desk}
        />
      </div>
    </div>
    <div id="page-overlays" class="contents">{render_slot(@overlays)}</div>
    <%!-- A thread has no tab bar, so on the phone its Update button lives at the foot of the
         open workbench instead of here. The place stays on every page: without it the patch
         takes out each element after the two and puts it back, which closes an open search
         dialog and lays out the whole rail again. --%>
    <div id="phone-dock" class="contents desk:hidden">
      <.live_component
        :if={not thread?(@nav_active)}
        module={OnticWeb.UpdateButton}
        id={OnticWeb.UpdateButton.id(:phone)}
        place={:phone}
      />
      <.tabbar nav_active={@nav_active} waiting={@waiting} />
    </div>
    <.more_sheet
      nav_active={@nav_active}
      current_path={@current_path}
      look_version={@look.version}
      chords={@chords}
    />
    <.live_component module={OnticWeb.NewThread} id="shell-new-thread" />
    <.live_component module={OnticWeb.QuickAct} id="shell-quick-act" nav_active={@nav_active} />
    <.live_component module={OnticWeb.AskSheet} id="shell-ask" />
    <.live_component module={OnticWeb.AboutSheet} id="shell-about" />
    <.live_component module={OnticWeb.AskPill} id="shell-ask-pill" />
    <.live_component module={OnticWeb.SnoozeMenu} id="shell-snooze" />
    <.live_component module={OnticWeb.PageSnap} id="page-snap-host" thread={@thread} />
    <.toasts flash={@flash} look_toast={@look.toast} dock={@dock}>
      {render_slot(@toast)}
    </.toasts>
    """
  end

  defp thread?({:thread, _slug}), do: true
  defp thread?(_active), do: false

  @doc """
  The CSS the root layout paints first: the newest version's, or the seed's
  when the request carries ?look=default.
  """
  @spec boot_css(map()) :: String.t()
  def boot_css(assigns) do
    default? = match?(%Plug.Conn{query_params: %{"look" => "default"}}, assigns[:conn])
    Cache.current(default?: default?).css
  end
end
