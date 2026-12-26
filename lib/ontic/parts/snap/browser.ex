defmodule Ontic.Parts.Snap.Browser do
  @moduledoc """
  Draws the copy of one of Ontic's pages the owner's browser sent
  (assets/js/page_copy.js) in headless Chromium and takes its picture
  (ontic.web.shell.req.page_snap_capture).

  A widget's capture ends on `--virtual-time-budget`, which answers no
  question about the page. This drives the browser over
  `--remote-debugging-pipe` instead. Chromium reads commands on file
  descriptor 3 and answers on 4; a one-line `sh` points those at the stdin
  and stdout erlexec holds, then becomes the browser, so no port opens and the
  whole group dies together.

  `capture/3` opens the URL at the size and theme asked, opens the copy's
  modal dialogs again, waits for its fonts and pictures, puts each scroller
  where the owner had it and takes the picture. `full` grows the window by
  what `#main` scrolls, to 4000 px at most, so the whole page fits.
  Everything ends within 8 seconds, and only loopback is reachable.
  """

  @timeout 8_000
  @max_height 4_000
  @pipe ~S(exec "$0" "$@" 3<&0 4>&1 </dev/null >/dev/null)

  @type shot :: %{
          width: pos_integer(),
          height: pos_integer(),
          dpr: pos_integer(),
          theme: String.t(),
          full: boolean()
        }

  @callback capture(String.t(), String.t(), shot()) ::
              {:ok, binary()} | {:error, :timeout | :failed}

  @doc "Takes `url`'s picture with the browser at `exe`."
  @spec capture(String.t(), String.t(), shot()) :: {:ok, binary()} | {:error, :timeout | :failed}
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

    height = run(conn, ready())
    if shot.full, do: size(conn, shot, min(height, @max_height))
    run(conn, scrolled(shot.full))
    %{"data" => data} = call(conn, "Page.captureScreenshot", %{format: "png"})
    {:ok, Base.decode64!(data)}
  end

  defp size(conn, shot, height) do
    call(conn, "Emulation.setDeviceMetricsOverride", %{
      width: shot.width,
      height: height,
      deviceScaleFactor: shot.dpr,
      mobile: shot.width <= 760
    })
  end

  # The copy holds no script, so nothing on it runs but this. It resolves with
  # the whole page's height once fonts and pictures are in, or after 3 seconds
  # without them.
  defp ready do
    """
    new Promise(done => {
      const start = () => {
        for (const dialog of document.querySelectorAll("dialog[data-copy-modal]")) dialog.showModal()
        document.activeElement?.blur?.()
        const pictures = [...document.images].filter(i => i.src && !i.complete)
          .map(i => new Promise(loaded => { i.onload = i.onerror = loaded }))
        const all = Promise.all([document.fonts.ready, ...pictures])
        Promise.race([all, new Promise(late => setTimeout(late, 3000))]).then(() => {
          const main = document.getElementById("main")
          done(innerHeight + (main ? main.scrollHeight - main.clientHeight : 0))
        })
      }
      document.readyState === "complete" ? start() : addEventListener("load", start)
    })
    """
  end

  # Puts every scroller back twice, since the first pass can bring rows into
  # view that take their real height only then, and ends what is animating.
  defp scrolled(full?) do
    """
    new Promise(done => {
      const frame = act => requestAnimationFrame(() => requestAnimationFrame(act))
      const put = () => {
        for (const el of document.querySelectorAll("[data-copy-scroll]")) {
          const [left, top] = el.dataset.copyScroll.split(" ")
          const whole = #{full?} && el.id === "main"
          el.scrollTo({left: +left, top: whole ? 0 : top === "end" ? el.scrollHeight : +top, behavior: "instant"})
        }
        for (const a of document.getAnimations()) { try { a.finish() } catch (_) {} }
      }
      put()
      frame(() => { put(); frame(() => done(true)) })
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
