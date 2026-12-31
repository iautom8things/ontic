// Import CLI session on /sessions searches the disk of a linked machine once the owner asks, and
// opens what it found there (ontic.web.shell.req.linked_import).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-import-there")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme, phone = width === 390
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const el = selector => tab.locator(selector)
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/import-there-" + name + "-" + at + ".png"})
    }
    try {
      await tab.goto(new URL("/sessions?import=1", page.url()).href)
      await el("#import-cli-empty, #import-cli-list").first().waitFor()
      await shot("1-here")
      await el("#import-cli-machine-button").click()
      await el("#import-cli-machine-" + (phone ? "sheet" : "menu") + " [data-value='sparebox']").click()
      await el("#import-cli-search-there").waitFor()
      want((await el("#import-cli-empty").innerText()).includes("Search sparebox"), "nothing says to search")
      want(!await el("#import-cli-list").count(), "sessions stand there before the owner asked")
      await shot("2-machine")
      await el("#import-cli-search-there").click()
      await el("#import-cli-row-3").waitFor()
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      if (phone) await el("#import-cli-list").scrollIntoViewIfNeeded()
      await shot("3-found")
      await el("#import-cli-open-0").click()
      await tab.waitForURL(/instances\/sparebox\/chat\/quay-rota/)
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
