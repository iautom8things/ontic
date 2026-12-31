// A session of a linked machine opens at its newest turns, goes back, lands on a turn that a link
// names, and draws what the agent showed (ontic.web.shell.req.linked_session).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-linked-menu")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/linked-session-" + name + "-" + at + ".png"})
    }
    const path = new URL("/instances/sparebox/sessions/rota", page.url()).href
    try {
      await tab.goto(path)
      await tab.locator("#remote-session").waitFor()
      await shot("1-open")
      await tab.locator("#t-60").waitFor()
      want(!await tab.locator("#t-35").count(), "more than the newest page")
      want((await tab.locator("#remote-session").innerText()).includes("412k in, 31k out, $2.40"), "no usage")
      await tab.locator("#t-58").scrollIntoViewIfNeeded()
      await tab.locator("#shown-part-hours", {hasText: "Thu"}).waitFor()
      await tab.locator("#t-59", {hasText: "crane_6: night"}).waitFor()
      await tab.locator("#part-gone-retry").waitFor()
      await tab.locator("#t-60").scrollIntoViewIfNeeded()
      await shot("2-shown")
      // What they read stays where it is when the turns before it come.
      const top = () => tab.locator("#t-36").evaluate(el => Math.round(el.getBoundingClientRect().top))
      await tab.locator("#remote-session-earlier").scrollIntoViewIfNeeded()
      const was = await top()
      await tab.locator("#remote-session-earlier").click()
      await tab.locator("#t-12").waitFor({state: "attached"})
      const now = await top()
      want(Math.abs(now - was) <= 2, "the turn moved by " + (now - was))
      await shot("3-earlier")
      await tab.goto("about:blank")
      await tab.goto(path + "#t-5")
      await tab.locator("#t-5[data-hit]").waitFor()
      want(await tab.locator("#t-5").evaluate(el => { const b = el.getBoundingClientRect(); return b.top >= (innerWidth < 500 ? 52 : 0) && b.top < innerHeight }), "the turn is off the screen")
      await tab.locator("#remote-session-more").waitFor({state: "attached"})
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      await shot("4-turn")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
