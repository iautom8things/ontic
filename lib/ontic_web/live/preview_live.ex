defmodule OnticWeb.PreviewLive do
  @moduledoc """
  /chat/:slug/preview, the tab Open preview opens (ontic.worktrees.preview).

  It starts the preview of the thread's worktree, says so while the app compiles,
  and then goes to the app in the same tab. A start that failed shows the app's last
  lines and Try again, and never starts again by itself. With six running it offers
  to stop the one idle longest and start this one. It stands outside the
  shell, since the app takes the tab over.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page: 1]

  alias Ontic.Previews
  alias OnticWeb.DiffDrawer
  alias OnticWeb.ThreadLive.Thread

  @poll_ms 1_000

  @impl Phoenix.LiveView
  def mount(%{"slug" => slug}, _session, socket) do
    socket =
      assign(socket, page_title: "Preview", slug: slug, path: nil, error: nil, log: "", idle: nil)

    {:ok, if(connected?(socket), do: open(socket), else: socket)}
  end

  defp open(socket) do
    path = socket.assigns.slug |> Thread.load() |> DiffDrawer.worktree()
    socket = assign(socket, :path, path)

    cond do
      not Previews.available?(path) ->
        assign(socket, :error, "This thread has no worktree with a preview.")

      not OnticWeb.Live.Preview.here?(socket) ->
        assign(
          socket,
          :error,
          "Previews open only on the computer you reach Ontic from as localhost."
        )

      match?(%{state: :failed}, Previews.get(path)) ->
        failed(socket)

      true ->
        start(socket)
    end
  end

  defp start(%{assigns: %{path: path}} = socket), do: started(socket, Previews.start(path))

  defp started(socket, :ok), do: look(assign(socket, error: nil, log: "", idle: nil))
  defp started(socket, {:error, {:full, idle}}), do: assign(socket, error: nil, idle: idle)
  defp started(socket, {:error, message}), do: assign(socket, error: message, idle: nil)

  defp look(%{assigns: %{path: path}} = socket) do
    case Previews.get(path) do
      %{state: :ready} = preview ->
        redirect(socket, external: Previews.url(preview))

      %{state: :starting} ->
        Process.send_after(self(), :look, @poll_ms)
        assign(socket, :log, Previews.log(path))

      %{state: :failed} ->
        failed(socket)

      nil ->
        assign(socket, :error, "The preview was stopped.")
    end
  end

  defp failed(%{assigns: %{path: path}} = socket),
    do: assign(socket, error: "The app did not start.", log: Previews.log(path))

  @impl Phoenix.LiveView
  def handle_event("replace", _params, %{assigns: %{idle: %{path: idle}, path: path}} = socket),
    do: {:noreply, started(socket, Previews.replace(idle, path))}

  def handle_event("replace", _params, socket), do: {:noreply, socket}

  def handle_event("retry", _params, %{assigns: %{path: "" <> _}} = socket),
    do: {:noreply, start(socket)}

  def handle_event("retry", _params, socket), do: {:noreply, open(socket)}

  @impl Phoenix.LiveView
  def handle_info(:look, socket), do: {:noreply, look(socket)}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <main id="preview" class="min-h-dvh bg-canvas text-ink">
      <.page class="grid content-start gap-4">
        <h1 class="text-title font-bold tracking-tight">Preview</h1>
        <p :if={@path} id="preview-worktree" class="text-body-sm text-ink-2">
          <OnticWeb.WorktreeComponents.badge name={Path.basename(@path)} />
        </p>
        <p
          :if={!@error and !@idle}
          id="preview-starting"
          role="status"
          class="flex items-center gap-2 text-body text-ink"
        >
          <.spinner size="md" /> Starting. The first time takes a few minutes, then a few seconds.
        </p>
        <div :if={@idle} id="preview-full" class="grid justify-items-start gap-3">
          <p class="text-body text-ink">
            Six previews run already. This one was idle longest:
          </p>
          <OnticWeb.WorktreeComponents.badge name={Path.basename(@idle.path)} />
          <.button id="preview-replace" type="button" phx-click="replace">
            Stop it and start this one
          </.button>
        </div>
        <.failure
          :if={@error}
          id="preview-failed"
          failure={
            %{
              what: "Opening a preview",
              error: Enum.join([@error, @log], "\n"),
              records: [{"thread", @slug}],
              modules: ["Ontic.Previews", "Ontic.Previews.Systemd"]
            }
          }
        >
          {@error}
          <:retry>
            <.button id="preview-retry" type="button" size="sm" phx-click="retry">Try again</.button>
          </:retry>
        </.failure>
        <pre
          :if={@log != ""}
          id="preview-log"
          class="rounded-lg bg-well px-3 py-2.5 font-mono text-caption whitespace-pre-wrap wrap-anywhere text-ink-2"
        >{@log}</pre>
      </.page>
    </main>
    """
  end
end
