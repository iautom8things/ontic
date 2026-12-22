defmodule OnticWeb.Live.Look do
  @moduledoc """
  The Look hook, mounted on every LiveView in `live_session :ontic`
  (ontic.look.req.live_style_element, ontic.look.req.undo_toast).

  It assigns `@look`, which `OnticWeb.Layouts.app/1` renders as the one
  `style#ontic-look`:

    * `css` - the compiled CSS this page shows: the newest version's, or
      the seed's for a page loaded with `?look=default`
    * `version` - the newest version the page has seen, which Undo and
      Restore pass as expected_version
    * `default?` - whether the page was loaded with `?look=default`; it
      holds across broadcasts, so a broken look never comes back on its own
    * `toast` - the look toast: who, by name, and what they did, with Undo
    * `own` - the version this page wrote, which raises no toast here

  Connected, it subscribes to the `look` topic. On `{:look_changed, n,
  who, what, labels}` it swaps the CSS and shows the toast. The toast stays until
  dismissed on the page whose thread asked for the change, which a thread
  names with the `:look_asker` assign (the who of its agent), and hides
  after 30 seconds everywhere else. Undo on the toast calls
  `Ontic.Look.undo/3` for that version at the page's version.

  A LiveView that shows look data itself, such as LookLive, exports
  `look_changed/2`; the hook calls it with the new version and the socket
  after each broadcast.
  """
  import Phoenix.Component, only: [assign: 3, update: 3]
  import Phoenix.LiveView

  alias Ontic.Look
  alias Ontic.Look.Cache

  @toast_ms 30_000

  @doc "How long the look toast shows on a page that did not ask for the change."
  @spec toast_ms() :: pos_integer()
  def toast_ms, do: @toast_ms

  def on_mount(:default, params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Ontic.PubSub, "look")

    current = Cache.current()
    default? = default?(params)

    look = %{
      css: css(default?, current),
      version: current.version,
      default?: default?,
      toast: nil,
      own: nil
    }

    socket =
      socket
      |> assign(:look, look)
      |> attach_hook(:look, :handle_params, &handle_params/3)
      |> attach_hook(:look, :handle_info, &handle_info/2)
      |> attach_hook(:look, :handle_event, &handle_event/3)

    {:cont, socket}
  end

  def applied(socket, version) do
    toast = toast(version.n, "You", did(version), false, version.diff != [])
    socket |> own(version.n) |> update(:look, &%{&1 | toast: toast})
  end

  @doc "Marks version `n` as written by this page, so its broadcast raises no toast here."
  @spec own(Phoenix.LiveView.Socket.t(), pos_integer()) :: Phoenix.LiveView.Socket.t()
  def own(socket, n),
    do: update(socket, :look, &%{&1 | own: n, toast: nil, version: max(&1.version || n, n)})

  @doc """
  How a version's who reads on a toast and in History: You, an agent by its
  name, Ops, Ontic or the backfill, never an id.
  """
  @spec who(String.t() | nil) :: String.t()
  def who("owner"), do: "You"
  def who("system:ops"), do: "Ops"
  def who("system:" <> _name), do: "Ontic"
  def who("backfill:" <> _run), do: "The backfill"

  def who("agent:" <> id) do
    case Ontic.Agents.get(id) do
      %{name: name} -> name
      nil -> "Unknown agent"
    end
  end

  def who(nil), do: "Someone"
  def who(other), do: other

  @doc """
  What the look toast says after the who: "changed the look: Warmer
  canvas", "changed the night look to Tokyo Night", "undid Warmer canvas", "restored the look to v4" or "restored the
  starting look". The version number stays on the Undo button.
  """
  @spec did(pos_integer(), String.t() | nil) :: String.t()
  def did(n, what) do
    did_for_version(Look.get_version(n), what)
  end

  @doc false
  def did(%Look.Version{} = version), do: did_for_version(version, version.what)

  defp did_for_version(version, what) do
    case version do
      %{undoes: undone} when is_integer(undone) -> "undid " <> undone_what(undone)
      %{restores: 1} -> "restored the starting look"
      %{restores: m} when is_integer(m) -> "restored the look to v#{m}"
      _change -> changed(what)
    end
  end

  # A night look's what already names the change (Look.apply_preset/3).
  defp changed("Night look changed to " <> name), do: "changed the night look to " <> name
  defp changed(what), do: "changed the look: #{what}"

  # An Undo names the change it undid, unless that was itself an Undo, a
  # Restore or v1, which only a version number tells apart.
  defp undone_what(n) do
    case Look.get_version(n) do
      %{n: m, undoes: nil, restores: nil, what: what} when m > 1 -> what
      _other -> "v#{n}"
    end
  end

  defp handle_params(params, _uri, socket) do
    default? = default?(params)

    socket =
      if default? == socket.assigns.look.default? do
        socket
      else
        update(socket, :look, &%{&1 | default?: default?, css: css(default?, Cache.current())})
      end

    {:cont, socket}
  end

  defp handle_info({:look_changed, n, who, what}, socket),
    do: handle_info({:look_changed, n, who, what, nil}, socket)

  defp handle_info({:look_changed, n, who, what, labels}, socket) do
    current = Cache.current()
    look = socket.assigns.look
    own? = n == look.own
    version = max(n, current.version || n)

    if version == look.version, do: OnticWeb.Preferences.refresh(preset_at: nil)

    look = %{look | version: version, css: css(look.default?, current)}

    look =
      if own? do
        %{look | own: nil}
      else
        sticky? = who == socket.assigns[:look_asker]
        labels = labels || %{who: who(who), did: did(n, what)}
        %{look | toast: toast(n, labels.who, labels.did, sticky?, labels[:undo?] != false)}
      end

    socket = assign(socket, :look, look)

    {:halt, if(own?, do: socket, else: reload_view(socket, n))}
  end

  defp handle_info({:look_toast_expired, timer}, socket) do
    socket =
      case socket.assigns.look.toast do
        %{timer: ^timer} -> update(socket, :look, &%{&1 | toast: nil})
        _other -> socket
      end

    {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp toast(n, who, what, sticky?, undo?) do
    timer = make_ref()
    unless sticky?, do: Process.send_after(self(), {:look_toast_expired, timer}, @toast_ms)
    %{n: n, who: who, what: what, sticky?: sticky?, timer: timer, undo?: undo?}
  end

  defp reload_view(socket, n) do
    if function_exported?(socket.view, :look_changed, 2),
      do: socket.view.look_changed(n, socket),
      else: socket
  end

  defp handle_event("look-undo", %{"n" => n}, socket) do
    n = String.to_integer(n)

    socket =
      case Look.undo(n, socket.assigns.look.version, via: "toast") do
        {:ok, %{version: version}} ->
          socket |> own(version.n) |> reload_view(version.n) |> put_flash(:info, "Undid v#{n}.")

        {:error, error} ->
          socket
          |> update(:look, &%{&1 | toast: nil})
          |> put_flash(:error, toast_error(error, n, socket.view))
      end

    {:halt, socket}
  end

  # A night look picked from the preferences group or the Look page
  # (ontic.look.req.presets). This page shows Undo at once, and the
  # broadcast swaps the CSS, including on a revision, as on
  # every other page.
  defp handle_event("look-preset", %{"preset" => key}, socket) do
    socket =
      case Look.apply_preset(key, socket.assigns.look.version, via: "preset") do
        {:ok, %{version: version}} ->
          socket |> applied(version) |> reload_view(version.n)

        {:error, :no_change} ->
          socket

        {:error, error} ->
          put_flash(socket, :error, Look.message(error))
      end

    {:halt, socket}
  end

  defp handle_event("look-toast-dismiss", _params, socket),
    do: {:halt, update(socket, :look, &%{&1 | toast: nil})}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # The toast is gone after a refused Undo, and History, where they can undo
  # or restore by hand, is on the Look page.
  # The toast's Undo refused: a newer look says so in its own words, and a
  # page other than the Look page says where History is.
  defp toast_error({:stale, current}, _n, _view),
    do: "The look changed to v#{current} first, so Undo did nothing."

  defp toast_error(error, n, OnticWeb.LookLive), do: Look.message(error, n)

  defp toast_error({:changed_by, _m} = error, n, _view),
    do: Look.message(error, n) <> " History is on the Look page."

  defp toast_error(error, n, _view), do: Look.message(error, n)

  defp default?(%{"look" => "default"}), do: true
  defp default?(_params), do: false

  defp css(true, _current), do: Cache.current(default?: true).css
  defp css(false, current), do: current.css
end
