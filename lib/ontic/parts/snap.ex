defmodule Ontic.Parts.Snap do
  @moduledoc """
  Captures a widget's document as a PNG in headless Chromium
  (ontic.tools.part_snap), for an agent's own screenshots and for Snap and
  draw.

  The browser is `config :ontic, :snap_browser` when set, else the newest
  Playwright `chrome-headless-shell` under the home's
  Playwright cache, else Chrome or Chromium on macOS or Linux. It is found
  again on every call, because Playwright deletes old builds. Each capture runs in a
  temporary folder, removed afterwards, in two passes through
  `Ontic.Ops.Cmd.run_group/3`, so the browser and all its children die
  together: `--dump-dom` reads the body's height the bridge writes, then
  `--screenshot` draws it at that height (at most 4000 px). The widget
  never rides the command line, which holds 64 KB: it goes into a page file
  in the temporary folder, as the srcdoc of a frame sandboxed like the
  thread's, so it has an opaque origin and cannot read or open a file. Its
  bridge posts the height to that page. Every request goes to a dead proxy,
  so nothing leaves the machine. Each pass gets 8 seconds, so a widget that
  never stops running ends in `:timeout`.

  With a `:height` the picture is that tall whatever the body holds, so
  `--dump-dom` is skipped and one pass does it. Everything else is the same.

  At most two captures run at once, under the `Ontic.Parts.Snaps` task
  supervisor; a third gets `:busy`. A caller with a slot of its own
  (`Ontic.Artifacts.Thumbs`) passes `slot: :caller`, and the capture then
  runs in its process and takes neither of the two. A capture's slot is free again by the
  time it returns, so a caller that runs two at a time never sees `:busy`.

  `page/4` takes the picture of one of Ontic's own pages under the same two
  slots, through `Ontic.Parts.Snap.Browser`
  (ontic.web.shell.req.page_snap_capture).
  """

  alias Ontic.{Accounts, Snaps}
  alias Ontic.Accounts.User
  alias Ontic.Ops.Cmd
  alias Ontic.Parts.Snap.Browser

  @timeout 8_000
  @max_height 4_000
  @ticket_ms to_timeout(second: 30)
  @browsers [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "chromium",
    "chromium-browser",
    "google-chrome",
    "google-chrome-stable",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser",
    "/opt/google/chrome/chrome"
  ]

  @type error :: :no_browser | :busy | :timeout | :failed

  @callback capture(String.t(), keyword()) :: {:ok, binary()} | {:error, error()}

  @doc """
  The PNG of `doc` at `width` CSS pixels and `dpr` device pixels each
  (default 1), in `theme` (`"light"`, the default, or `"dark"`), the color
  scheme its frame holds as the thread's does. It is as tall as the body, or
  `height` CSS pixels when given. `slot: :caller` runs it in the calling
  process, outside the two slots.
  """
  @spec capture(String.t(), keyword()) :: {:ok, binary()} | {:error, error()}
  def capture(doc, opts) do
    shot = %{
      width: Keyword.fetch!(opts, :width),
      height: opts[:height],
      dpr: Keyword.get(opts, :dpr, 1),
      theme: if(opts[:theme] == "dark", do: "dark", else: "light")
    }

    case {browser(), opts[:slot]} do
      {nil, _slot} -> {:error, :no_browser}
      {exe, :caller} -> run(exe, doc, shot)
      {exe, _shared} -> supervised(fn -> run(exe, doc, shot) end)
    end
  end

  @doc """
  The picture of `copy`, one of Ontic's pages as `user` has it open: its
  `html`, and the `live_socket_id` its widgets are shown under. It is drawn at
  `shot`'s size and theme. The browser opens `base` at
  /snaps/enter/:ticket, a ticket that works once and for 30 seconds, and holds
  a session token made for this capture alone, so the copy's own files load.
  The token is deleted when the capture ends, however it ends, and a ticket
  nobody used goes with it.
  """
  @spec page(
          User.t(),
          String.t(),
          %{html: String.t(), live_socket_id: String.t() | nil},
          Browser.shot()
        ) ::
          {:ok, binary()} | {:error, error()}
  def page(%User{} = user, base, copy, shot) do
    driver = Ontic.Env.get(:page_browser, Browser)

    case browser() do
      nil ->
        {:error, :no_browser}

      exe ->
        supervised(fn ->
          token = Accounts.generate_user_session_token(user)
          ticket = Snaps.put(Map.merge(copy, %{token: token, theme: shot.theme}), @ticket_ms)

          try do
            driver.capture(exe, base <> "/snaps/enter/" <> ticket, shot)
          after
            Snaps.take(ticket)
            Accounts.delete_user_session_token(token)
          end
        end)
    end
  end

  @doc "The browser a capture runs, or nil when the machine has none."
  @spec browser() :: String.t() | nil
  def browser do
    case Ontic.Env.get(:snap_browser) do
      path when is_binary(path) ->
        if File.regular?(path), do: path

      _ ->
        newest_shell(Ontic.Paths.home()) || Enum.find_value(@browsers, &System.find_executable/1)
    end
  end

  @doc false
  def newest_shell(home) do
    cache =
      if :os.type() == {:unix, :linux},
        do: ".cache/ms-playwright",
        else: "Library/Caches/ms-playwright"

    root = Path.join([home, cache, "chromium_headless_shell-*"])

    ["chrome-headless-shell-*/chrome-headless-shell", "chrome-*/headless_shell"]
    |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
    |> Enum.max_by(&build/1, fn -> nil end)
  end

  defp build(path) do
    case Regex.run(~r/chromium_headless_shell-(\d+)/, path, capture: :all_but_first) do
      [n] -> String.to_integer(n)
      _ -> 0
    end
  end

  # The task finishes within its own timeouts even when the caller dies,
  # so a slot never leaks. The result arrives before the task's DOWN, and
  # this returns only once the supervisor has let the slot go.
  @doc false
  def supervised(fun) do
    caller = self()
    ref = make_ref()

    case Task.Supervisor.start_child(Ontic.Parts.Snaps, fn -> send(caller, {ref, fun.()}) end) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} ->
            await_slot(pid)

            receive do
              {^ref, result} -> result
            after
              0 -> {:error, :failed}
            end
        end

      {:error, :max_children} ->
        {:error, :busy}
    end
  end

  # The supervisor may hear of the task's exit after its caller does. The
  # task is dead, so this ends as soon as that exit is handled.
  defp await_slot(pid) do
    if pid in Task.Supervisor.children(Ontic.Parts.Snaps), do: await_slot(pid), else: :ok
  end

  defp run(exe, doc, shot) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ontic-snap-" <> Base.url_encode64(:crypto.strong_rand_bytes(9))
      )

    try do
      File.mkdir_p!(dir)

      with {:ok, height} <- probe(exe, dir, doc, shot),
           png = Path.join(dir, "out.png"),
           {:ok, {_out, 0}} <-
             Cmd.run_group(
               exe,
               flags(dir) ++
                 [
                   "--window-size=#{shot.width},#{height}",
                   "--force-device-scale-factor=#{shot.dpr}",
                   "--screenshot=" <> png,
                   page(dir, "shot", doc, shot.theme, height)
                 ],
               timeout: @timeout,
               separate_stderr?: true
             ),
           {:ok, bytes} <- File.read(png) do
        {:ok, bytes}
      else
        {:error, :timeout} -> {:error, :timeout}
        _ -> {:error, :failed}
      end
    after
      File.rm_rf(dir)
    end
  end

  # The page a pass loads: the widget in a frame `height` px tall, sandboxed
  # as the thread's is. The frame paints its theme's Canvas, since a frame
  # is see-through and this page is white. The page takes the height the
  # widget's bridge posts into data-ontic-h, where `--dump-dom` reads it.
  defp page(dir, name, doc, theme, height) do
    path = Path.join(dir, name <> ".html")
    srcdoc = doc |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

    File.write!(path, [
      ~s(<!doctype html><html><head><meta charset="utf-8">),
      ~s(<style>html,body{margin:0}iframe{display:block;border:0;width:100%;height:#{height}px;color-scheme:#{theme};background:Canvas}</style>),
      "<script>",
      ~s|addEventListener("message", e => { const f = document.querySelector("iframe"), h = e.data?.onticH; |,
      ~s|if (f && e.source === f.contentWindow && Number.isInteger(h)) document.documentElement.dataset.onticH = h })|,
      "</script></head><body>",
      ~s(<iframe sandbox="allow-scripts" referrerpolicy="no-referrer" allow="" srcdoc="),
      srcdoc,
      ~s("></iframe></body></html>)
    ])

    "file://" <> path
  end

  defp probe(_exe, _dir, _doc, %{height: height}) when is_integer(height), do: {:ok, height}

  defp probe(exe, dir, doc, shot) do
    url = page(dir, "probe", doc, shot.theme, 800)
    args = flags(dir) ++ ["--window-size=#{shot.width},800", "--dump-dom", url]

    case Cmd.run_group(exe, args, timeout: @timeout, separate_stderr?: true) do
      {:ok, {{dom, _err}, 0}} ->
        case Regex.run(~r/data-ontic-h="(\d+)"/, dom, capture: :all_but_first) do
          [h] -> {:ok, h |> String.to_integer() |> max(1) |> min(@max_height)}
          nil -> {:ok, 800}
        end

      {:error, :timeout} ->
        {:error, :timeout}

      _ ->
        {:error, :failed}
    end
  end

  defp flags(dir) do
    [
      "--headless",
      "--disable-gpu",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-extensions",
      "--disable-background-networking",
      "--disable-sync",
      "--disable-component-update",
      "--disable-crash-reporter",
      "--disable-breakpad",
      "--use-mock-keychain",
      "--hide-scrollbars",
      "--mute-audio",
      "--user-data-dir=" <> Path.join(dir, "profile"),
      "--proxy-server=127.0.0.1:9",
      "--proxy-bypass-list=<-loopback>",
      # WebRTC does not ask the proxy for UDP, so it gets none.
      "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
      "--virtual-time-budget=1500"
    ]
  end
end
