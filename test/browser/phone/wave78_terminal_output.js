// Add output to message (ontic.terminals.page_output): the last lines of a terminal stand as a chip
// over the message field, and the field stays free.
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
    const press = selector => phone ? el(selector).tap() : el(selector).click()
    const chip = "#composer-chips [data-chip=output]"
    try {
      await tab.goto(new URL("/threads", page.url()).href)
      const row = el("#main a[data-thread-row]:has-text('Serve the tide tables')").first()
      await row.waitFor()
      await tab.goto(new URL(await row.getAttribute("href"), page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      if (width < 1440) await press("#workbench-toggle")
      await press("#workbench-terminal-list button[data-item]:has-text('checks')")
      await tab.waitForFunction(() => document.querySelector(".o-terminal:not([data-parked]) .xterm-rows")?.innerText.includes("2 files changed"))
      await press("#terminal-more-button")
      await press("#terminal-more-message")
      await el(chip).waitFor()
      const words = await el(chip).innerText()
      want(/checks\s+last 5 lines/.test(words), "the chip says " + JSON.stringify(words))
      await tab.waitForTimeout(600)
      want(await el("#composer-input").inputValue() === "", "the lines stand in the field")
      if (!phone) want(await tab.evaluate(() => document.activeElement?.id === "composer-input"), "the field has no keyboard")
      const box = await el(chip).boundingBox(), field = await el("#composer-input").boundingBox()
      want(box.y + box.height <= field.y + 1, "the chip does not stand over the field")
      want(await tab.evaluate(s => { const b = document.querySelector(s).getBoundingClientRect(); return !!document.elementFromPoint(b.left + 20, b.top + b.height / 2)?.closest(s) }, chip), "something lies over the chip")
      await tab.screenshot({path: proof + "/output-chip-" + at + ".png"})
      await tab.reload()
      await el(chip).waitFor()
      await press(chip + " button")
      await el(chip).waitFor({state: "detached"})
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await tab.screenshot({path: proof + "/output-miss-" + at + ".png"}).catch(() => {})
    } finally { await context.close() }
  }
  await act("terminals-off")
  if (misses.length) throw Error(misses.join(" | "))
}
