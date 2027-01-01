// What waits beside a terminal (ontic.terminals.page_chat, page_tray, page_keyboard): the code of a
// message, a command an agent proposes, and a terminal where the agent types. And lines that run
// on after a flick (page_phone).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-terminal-code")
  await page.goto(new URL("/threads", page.url()).href)
  const row = page.locator("#main a[data-thread-row]", {hasText: "Check the gauges"}).first()
  await row.waitFor()
  const path = await row.getAttribute("href")
  for (const look of ["dark", "light"]) for (const width of [1440, 1280, 390]) {
    await act("terminals-none")
    const phone = width === 390, at = width + "-" + look
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height: phone ? 844 : 900},
      colorScheme: look, hasTouch: phone, isMobile: phone, deviceScaleFactor: phone ? 2 : 1})
    await context.addInitScript(() => {
      window.sent = []
      const send = WebSocket.prototype.send
      WebSocket.prototype.send = function (data) {
        if (typeof data === "string" && this.url.includes("/terminal/")) window.sent.push(JSON.parse(data))
        return send.call(this, data)
      }
    })
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const el = selector => tab.locator(selector)
    const shot = name => tab.screenshot({path: proof + "/tray-" + name + "-" + at + ".png"})
    const press = selector => phone ? el(selector).tap() : el(selector).click()
    const said = type => tab.evaluate(type => window.sent.filter(m => m.type === type).map(m => m.answer || "yes").join(), type)
    const live = ".o-terminal:not([data-parked])"
    const reads = async words => {
      for (let n = 0; n < 60; n++) {
        if (await tab.evaluate(([s, w]) => document.querySelector(s + " .xterm-rows")?.innerText.includes(w), [live, words])) return true
        await tab.waitForTimeout(100)
      }
      return false
    }
    try {
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      const codes = el("#entries .md-code")
      await codes.first().waitFor()
      await tab.waitForTimeout(800)
      want(await el("#entries .md-run:visible").count() === 2, "the shell's code has " + await el("#entries .md-run:visible").count() + " buttons")
      want(!(await codes.nth(2).locator(".md-run").count()), "Elixir has a button for a terminal")
      const bar = await codes.nth(1).locator(".md-code-bar").boundingBox(), button = await codes.nth(1).locator(".md-run").boundingBox()
      want(button.x + button.width <= bar.x + bar.width, "the button leaves its bar")
      if (phone) want(button.height >= 44, "the button has " + button.height + " px")
      await shot("code")

      // The first one opens a terminal, and nothing runs until they say so. Enter is for it.
      phone ? await codes.nth(1).locator(".md-run").tap() : await codes.nth(1).locator(".md-run").click()
      await el("#terminal-tray[data-own]").waitFor()
      const command = await el("#terminal-tray-command").innerText()
      want(command === "mix ecto.migrate\nmix quay.tides --month march", "the tray shows " + JSON.stringify(command))
      want(await el("#workbench-terminal").isVisible(), "no terminal opened")
      await tab.waitForTimeout(600)
      want(await tab.evaluate(() => document.activeElement?.id === "terminal-run"), "Enter is not for Run")
      const fits = await tab.evaluate(() => {
        const tray = document.getElementById("terminal-tray").getBoundingClientRect(), foot = document.getElementById("terminal-foot").getBoundingClientRect()
        return {gap: Math.abs(tray.bottom - foot.top), foot: foot.bottom <= innerHeight + 1, sideways: document.documentElement.scrollWidth > innerWidth}
      })
      want(fits.gap < 2 && fits.foot && !fits.sideways, "the tray does not fit: " + JSON.stringify(fits))
      await shot("chat")
      await act("terminal-busy")
      await tab.keyboard.press("Enter")
      await el("#terminal-tray-note", {hasText: "A program runs in the terminal"}).waitFor()
      want(await said("answer") === "run", "Enter answered " + await said("answer"))
      await tab.waitForTimeout(300)
      want(await tab.evaluate(() => document.activeElement?.id === "terminal-run"), "Enter is not for Run again")
      await shot("busy")
      await act("terminal-idle")
      await press("#terminal-run")
      await el("#terminal-tray").waitFor({state: "detached"})
      want(await tab.evaluate(() => !!document.activeElement?.closest(".o-terminal")), "the terminal has no keyboard after Run")

      // An agent's proposal. It takes no focus, since they may be typing.
      await act("terminals-agent")
      await tab.reload()
      await el(".phx-connected #thread-top").waitFor()
      if (width < 1440) await press("#workbench-toggle")
      await press("#workbench-terminal-list button[data-item]:has-text('checks')")
      want(await reads("2 files changed"), "the shared screen is not there")
      await act("terminal-stages")
      await el("#terminal-tray:not([data-own])").waitFor()
      await tab.waitForTimeout(300)
      want(await tab.evaluate(() => document.activeElement?.id !== "terminal-run"), "an agent's command took the keyboard")
      await shot("staged")
      await press("#terminal-dismiss")
      await el("#terminal-tray").waitFor({state: "detached"})

      // A terminal of the agent's own.
      if (phone) await press("#workbench-back")
      await press("#workbench-terminal-list button[data-item]:has-text('tide server')")
      want(await reads("Running Quay"), "the agent's screen is not there")
      await el("#terminal-says[data-says=typing]").waitFor()
      await shot("typing")
      if (phone) await press("#terminal-take-over")
      else { await press(live); await tab.keyboard.type("x") }
      await el("#terminal-says[data-says=keyboard]").waitFor()
      if (!phone) {
        await el("#terminal-hand-back[disabled]").waitFor()
        await shot("unsent")
        await tab.keyboard.press("Control+c")
      }
      await el("#terminal-hand-back:not([disabled])").waitFor()
      await shot("paused")
      await press("#terminal-hand-back")
      await el("#terminal-says[data-says=typing]").waitFor()

      if (phone) {
        await press("#workbench-back")
        await press("#workbench-terminal-list button[data-item]:has-text('shell')")
        await act("terminal-long")
        want(await reads("the end"), "a long output does not end")
        const line = () => tab.evaluate(s => Number(document.querySelector(s + " .xterm-rows").innerText.match(/line (\d+)/)?.[1]), live)
        const pull = rest => tab.evaluate(async ([s, rest]) => {
          const host = document.querySelector(s), box = host.getBoundingClientRect(), x = box.left + 100, on = document.elementFromPoint(x, box.top + 100)
          const send = (name, touches) => on.dispatchEvent(Object.assign(new Event(name, {bubbles: true, cancelable: true}), {touches}))
          send("touchstart", [{clientX: x, clientY: box.top + 60}])
          for (let n = 1; n <= 6; n++) { send("touchmove", [{clientX: x, clientY: box.top + 60 + 30 * n}]); await new Promise(done => setTimeout(done, 16)) }
          await new Promise(done => setTimeout(done, rest))
          send("touchend", [])
        }, [live, rest])
        await pull(300)
        const held = await line()
        await tab.waitForTimeout(300)
        want(held === await line(), "a finger that rested sends the lines on: " + held + ", " + await line())
        await pull(0)
        const left = await line()
        await tab.waitForTimeout(300)
        const on = await line()
        await tab.waitForTimeout(3500)
        const rest = await line()
        await tab.waitForTimeout(300)
        want(on < left, "the lines stop with the finger: " + left + ", " + on)
        want(rest < on && rest === await line(), "the lines do not come to rest: " + on + ", " + rest + ", " + await line())
      }
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await shot("miss").catch(() => {})
    } finally { await context.close() }
  }
  await act("terminals-off")
  if (misses.length) throw Error(misses.join(" | "))
}
