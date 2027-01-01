// A command that Ask first holds in a terminal (ontic.terminals.held): its row at the end of the
// thread, and the tray with Deny and Allow once.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  for (const look of ["dark", "light"]) for (const width of [1440, 1280, 390]) {
    await act("seed-terminal-rows")
    const phone = width === 390, at = width + "-" + look
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height: phone ? 844 : 900},
      colorScheme: look, hasTouch: phone, isMobile: phone, deviceScaleFactor: phone ? 2 : 1})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const el = selector => tab.locator(selector)
    const shot = name => tab.screenshot({path: proof + "/held-" + name + "-" + at + ".png"})
    const press = selector => phone ? el(selector).tap() : el(selector).click()
    const shut = async () => { if (width < 1440) { await press("#workbench-close"); await tab.waitForTimeout(400) } }
    try {
      await tab.goto(new URL("/threads", page.url()).href)
      await el("#main a[data-thread-row]:has-text('Serve the tide tables')").first().waitFor()
      const path = await el("#main a[data-thread-row]:has-text('Serve the tide tables')").first().getAttribute("href")
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      await act("terminal-holds")
      await tab.reload()
      const rows = "#entries [id^=hold-][id$=-marker]"
      await tab.waitForFunction(s => document.querySelectorAll(s).length === 2, rows)
      const first = rows + ":has-text('rm -rf')"
      const says = await el(first).innerText()
      want(says.includes("tide server") && says.includes("rm -rf priv/static/tides ↵ mix quay.tides"), "the row says " + says)
      for (const box of await Promise.all((await el(rows).all()).map(r => r.boundingBox())))
        want(box.height >= (phone ? 44 : 48) && box.height < 64, "a row has " + box.height + " px")
      want(!(await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)), "the page goes sideways")
      await el(rows).last().scrollIntoViewIfNeeded()
      await tab.waitForTimeout(400)
      await shot("row")

      // The tray shows the command of the row they press, also when an older one waits.
      await press(rows + ":has-text('--check')")
      await el("#terminal-tray-command:has-text('mix quay.tides --check')").waitFor()
      await shut()
      await press(first)
      await el("#terminal-tray-command:has-text('rm -rf')").waitFor()
      await tab.waitForFunction(() => document.querySelector(".o-terminal:not([data-parked]) .xterm-rows")?.innerText.includes("Running Quay"))
      await el("#terminal-says[data-says=held]").waitFor()
      want((await el("#terminal-tray").innerText()).includes("1 more waits after it."), "the tray says nothing of the second")
      await tab.waitForTimeout(500)
      for (const button of ["#terminal-deny", "#terminal-allow"]) {
        const box = await el(button).boundingBox()
        want(!phone || box.height >= 44, button + " has " + box.height + " px")
        want(box.x >= 0 && box.x + box.width <= width, button + " stands outside")
      }
      await tab.waitForTimeout(500)
      await shot("tray")
      // Two quick clicks: the second finds the next command in that place, and does nothing.
      await tab.evaluate(() => new Promise(done => {
        const tray = document.getElementById("terminal-tray"), was = tray.dataset.held
        const allow = () => document.getElementById("terminal-allow").click()
        new MutationObserver((_seen, watch) => {
          if (tray.dataset.held === was) return
          watch.disconnect(); allow(); done()
        }).observe(tray, {attributes: true})
        allow()
      }))
      await tab.waitForTimeout(700)
      await el("#terminal-tray:has-text('mix quay.tides --check')").waitFor()
      want(!(await el("#terminal-tray-more").count()), "the tray counts one that is answered")
      await press("#terminal-deny")
      await el("#terminal-tray").waitFor({state: "detached"})
      await shut()
      await tab.waitForFunction(() => !document.querySelector("#entries")?.innerText.includes("Your call"))
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await shot("miss").catch(() => {})
    } finally { await context.close() }
  }
  await act("terminals-off")
  if (misses.length) throw Error(misses.join(" | "))
}
