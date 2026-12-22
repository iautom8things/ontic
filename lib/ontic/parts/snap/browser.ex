defmodule Ontic.Parts.Snap.Browser do
  @moduledoc """
  Opens one of Ontic's own pages in headless Chromium and takes its picture
  once the page has settled (ontic.web.shell.req.page_snap_capture).

  A widget's capture ends on `--virtual-time-budget`, which a page with a
  LiveView cannot use: the virtual clock runs out before the socket has
  joined, so the picture shows "Loading messages" and an empty Home. This
  drives the browser over `--remote-debugging-pipe` instead. Chromium reads
  commands on file descriptor 3 and answers on 4; a one-line `sh` points
  those at the stdin and stdout erlexec holds, then becomes the browser, so
  no port opens and the whole group dies together.

  `capture/3` opens the URL at the size and theme asked, waits until the
  LiveView is connected, its spinners are gone and nothing has changed for a
  quarter second, or until 5 seconds have passed, then scrolls as asked and
  takes the picture. `full` grows the window by what `#main` scrolls, to
  4000 px at most, so the whole page fits. `pick` names an element by
  its selector, and the answer carries its box in the picture's CSS pixels.
  Everything ends within 8 seconds, and only loopback is reachable.
  """

  @timeout 8_000
  @max_height 4_000
  @overlays ~w(artifacts diff info tickets)
  @pipe ~S(exec "$0" "$@" 3<&0 4>&1 </dev/null >/dev/null)

  @type shot :: %{
          optional(:overlay) => String.t() | nil,
          width: pos_integer(),
          height: pos_integer(),
          dpr: pos_integer(),
          theme: String.t(),
          full: boolean(),
          scroll: non_neg_integer() | :end,
          pick: String.t() | nil
        }
  @type taken :: %{png: binary(), rect: map() | nil}

  @callback capture(String.t(), String.t(), shot()) ::
              {:ok, taken()} | {:error, :timeout | :failed}

  @doc "Takes `url`'s picture with the browser at `exe`."
  @spec capture(String.t(), String.t(), shot()) :: {:ok, taken()} | {:error, :timeout | :failed}
  def capture(exe, url, shot) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ontic-page-snap-" <> Base.url_encode64(:crypto.strong_rand_bytes(9))
      )

    deadline = now() + @timeout

    try do
      File.mkdir_p!(dir)

      # A start can lose erlexec's setpgid race and die before it answers
      # anything (Ontic.Ops.Cmd retries the same way), so it gets one more.
      case browse(exe, dir, url, shot, deadline) do
        {:error, :no_answer} -> browse(exe, dir, url, shot, deadline)
        result -> result
      end
      |> case do
        {:error, :no_answer} -> {:error, :failed}
        result -> result
      end
    after
      File.rm_rf(dir)
    end
  end

  defp browse(exe, dir, url, shot, deadline) do
    options = [
      {:group, 0},
      :kill_group,
      {:kill_timeout, 1},
      :monitor,
      :stdin,
      :stdout,
      {:stderr, :null}
    ]

    case :exec.run(["/bin/sh", "-c", @pipe, exe | flags(dir)], options) do
      {:ok, pid, os_pid} ->
        conn = %{pid: pid, os: os_pid, deadline: deadline, session: nil}

        try do
          drive(conn, url, shot)
        catch
          {:browser, reason} -> {:error, reason}
        after
          stop(conn)
        end

      {:error, _reason} ->
        {:error, :failed}
    end
  end

  defp drive(conn, url, shot) do
    %{"targetId" => target} =
      call(conn, "Target.createTarget", %{url: "about:blank"}, :no_answer)

    %{"sessionId" => session} =
      call(conn, "Target.attachToTarget", %{targetId: target, flatten: true})

    conn = %{conn | session: session}
    phone? = shot.width <= 760

    size(conn, shot, shot.height)
    call(conn, "Emulation.setTouchEmulationEnabled", %{enabled: phone?})

    call(conn, "Emulation.setEmulatedMedia", %{
      features: [
        %{name: "prefers-color-scheme", value: shot.theme},
        %{name: "prefers-reduced-motion", value: "reduce"}
      ]
    })

    if call(conn, "Page.navigate", %{url: url})["errorText"], do: throw({:browser, :failed})

    page = run(conn, settled(shot[:overlay]))
    if page["path"] == "/login", do: throw({:browser, :failed})
    if shot.full, do: size(conn, shot, min(page["height"], @max_height))

    rect = run(conn, frame(shot))
    %{"data" => data} = call(conn, "Page.captureScreenshot", %{format: "png"})
    {:ok, %{png: Base.decode64!(data), rect: rect}}
  end

  defp size(conn, shot, height) do
    call(conn, "Emulation.setDeviceMetricsOverride", %{
      width: shot.width,
      height: height,
      deviceScaleFactor: shot.dpr,
      mobile: shot.width <= 760
    })
  end

  # Resolves once the page is connected, shows no spinner and has held still
  # for 250 ms. A page that keeps a spinner or a streaming reply is taken
  # after 3 seconds, and one that never connects after 5, as it stands.
  defp settled(overlay) do
    overlay = if overlay in @overlays, do: overlay

    """
    new Promise(done => {
      const start = Date.now()
      let moved = start
      const drawer = #{Jason.encode!(overlay)}
      const target = {artifacts: "artifacts-sheet", diff: "diff-sheet", info: "session-info", tickets: "bw-quick-drawer"}[drawer]
      let requested = false
      const watch = new MutationObserver(() => { moved = Date.now() })
      watch.observe(document, {subtree: true, childList: true, attributes: true, characterData: true})
      const look = () => {
        const spent = Date.now() - start
        const joined = document.querySelector("[data-phx-main]")?.classList.contains("phx-connected")
        if (joined && target && !document.getElementById(target) && spent < 3000) {
          if (!requested) {
            if (drawer === "tickets") {
              const mac = /mac|iphone|ipad|ios/i.test(navigator.userAgentData?.platform || navigator.platform)
              document.body.dispatchEvent(new KeyboardEvent("keydown", {key: "b", bubbles: true, metaKey: mac, ctrlKey: !mac}))
              requested = true
            } else {
              const trigger = {artifacts: "artifacts-toggle", diff: "diff-drawer-toggle", info: "thread-info"}[drawer]
              const button = document.getElementById(trigger)
              if (button) {
                button.click()
                requested = true
              }
            }
          }
          return setTimeout(look, 50)
        }
        const busy = [...document.querySelectorAll("[data-spinner]")].some(e => e.getClientRects().length)
        const still = document.readyState === "complete" && Date.now() - moved > 250
        if (!(joined && ((still && !busy) || spent > 3000)) && spent < 5000) return setTimeout(look, 50)
        watch.disconnect()
        const main = document.getElementById("main")
        const height = innerHeight + (main ? main.scrollHeight - main.clientHeight : 0)
        document.fonts.ready.then(() => done({path: location.pathname, height}))
      }
      look()
    })
    """
  end

  # Scrolls #main where they had it, gives the page two frames to draw and
  # answers the picked element's box.
  defp frame(shot) do
    """
    new Promise(done => {
      const main = document.getElementById("main")
      const to = #{if shot.full, do: 0, else: Jason.encode!(shot.scroll)}
      if (main) main.scrollTop = to === "end" ? main.scrollHeight : to
      document.activeElement?.blur?.()
      requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(() => {
        let el = null
        try { el = document.querySelector(#{Jason.encode!(shot.pick || "")}) } catch (_) {}
        const r = el?.getBoundingClientRect()
        done(r ? {x: Math.round(r.x), y: Math.round(r.y), w: Math.round(r.width), h: Math.round(r.height)} : null)
      }, 120)))
    })
    """
  end

  defp run(conn, js) do
    case call(conn, "Runtime.evaluate", %{
           expression: js,
           awaitPromise: true,
           returnByValue: true
         }) do
      %{"exceptionDetails" => _} -> throw({:browser, :failed})
      %{"result" => result} -> result["value"]
    end
  end

  # One command and its answer. Commands run one at a time, so any other
  # message is an event and passes by. `gone` is the reason when the browser
  # dies before it answers.
  defp call(conn, method, params, gone \\ :failed) do
    id = System.unique_integer([:positive])
    message = %{id: id, method: method, params: params}
    message = if conn.session, do: Map.put(message, :sessionId, conn.session), else: message

    case :exec.send(conn.pid, Jason.encode!(message) <> <<0>>) do
      :ok -> answer(conn, id, [], gone)
      _error -> throw({:browser, gone})
    end
  end

  defp answer(%{os: os} = conn, id, buffer, gone) do
    receive do
      {:stdout, ^os, chunk} -> read(conn, id, buffer, chunk, gone)
      {:DOWN, ^os, :process, _pid, _reason} -> throw({:browser, gone})
    after
      max(conn.deadline - now(), 0) -> throw({:browser, :timeout})
    end
  end

  # Messages end in a NUL. A picture arrives in many chunks, so the buffer
  # joins only when one is whole.
  defp read(conn, id, buffer, chunk, gone) do
    case :binary.split(chunk, <<0>>) do
      [_partial] ->
        answer(conn, id, [buffer | chunk], gone)

      [last, rest] ->
        case Jason.decode!(IO.iodata_to_binary([buffer | last])) do
          %{"id" => ^id, "result" => result} -> result
          %{"id" => ^id} -> throw({:browser, :failed})
          _event -> read(conn, id, [], rest, gone)
        end
    end
  end

  defp stop(%{os: os}) do
    Ontic.Ops.Cmd.kill_group(os)
    flush(os)
  end

  defp flush(os) do
    receive do
      {:stdout, ^os, _chunk} -> flush(os)
      {:DOWN, ^os, :process, _pid, _reason} -> :ok
    after
      1_000 -> :ok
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
      "--proxy-bypass-list=127.0.0.1",
      "--remote-debugging-pipe",
      "about:blank"
    ]
  end

  defp now, do: System.monotonic_time(:millisecond)
end
