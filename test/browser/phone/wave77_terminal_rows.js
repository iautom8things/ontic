// What a thread says of terminals (ontic.terminals.page_opened, page_waits): the row where an agent
// opened one, and the row of a command that waits for the owner.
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
    const shot = name => tab.screenshot({path: proof + "/rows-" + name + "-" + at + ".png"})
    const press = selector => phone ? el(selector).tap() : el(selector).click()
    const shut = async () => { if (width < 1440) { await press("#workbench-close"); await tab.waitForTimeout(400) } }
    const opened = "#entries [data-open-terminal]", waits = "#terminal-waits [data-open-terminal]"
    try {
      await tab.goto(new URL("/threads", page.url()).href)
      await el("#main a[data-thread-row]:has-text('Serve the tide tables')").first().waitFor()
      const path = await el("#main a[data-thread-row]:has-text('Serve the tide tables')").first().getAttribute("href")
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      await el(opened + ":enabled:has-text('Open')").waitFor()
      want(/tide server\s+.+ opened a terminal/.test(await el(opened).innerText()), "the row says " + await el(opened).innerText())
      want(!(await el(waits).count()), "a command waits already")
      await act("terminal-proposes")
      await el(waits).waitFor()
      want((await el(waits).innerText()).includes("git add -A ↵ git commit -m"), "the row says " + await el(waits).innerText())
      for (const row of [opened, waits]) {
        const box = await el(row).boundingBox()
        want(box.height >= (phone ? 44 : 48) && box.height < 64, row + " has " + box.height + " px")
      }
      want(!(await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)), "the page goes sideways")
      await el(waits).scrollIntoViewIfNeeded()
      await tab.waitForTimeout(300)
      await shot("both")

      await press(waits)
      await el("#terminal-tray-command").waitFor()
      await tab.waitForTimeout(500)
      await shot("waits")
      await press("#terminal-dismiss")
      await el(waits).waitFor({state: "detached"})
      await shut()

      await press(opened)
      await el("#workbench-terminal").waitFor()
      await el("#terminal-says[data-says=typing]").waitFor()
      await tab.waitForTimeout(500)
      await shot("opened")
      // Its last screen is still there, so the row opens it. Then it leaves the list.
      await act("terminal-tides-end")
      await el("#terminal-close").waitFor()
      want(await el(opened).isEnabled(), "the last screen does not open any more")
      await press("#terminal-close")
      await shut()
      await el(opened + ":disabled:has-text('ended')").waitFor()
      await shot("ended")
      await tab.reload()
      await el(opened + ":disabled:has-text('ended')").waitFor()
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await shot("miss").catch(() => {})
    } finally { await context.close() }
  }
  await act("terminals-off")
  if (misses.length) throw Error(misses.join(" | "))
}
