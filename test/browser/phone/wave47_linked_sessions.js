// /sessions lists the sessions of a linked machine among this one's, goes on in both, narrows to
// one machine, opens a row where it is, and says when a machine is away
// (ontic.web.shell.req.linked_sessions).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-linked-sessions")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/linked-sessions-" + name + "-" + at + ".png"})
    }
    const path = new URL("/sessions", page.url()).href
    const far = tab.locator("#sessions > a[id^='session-row-sparebox--']")
    const rows = tab.locator("#sessions > a")
    try {
      await tab.goto(path)
      await tab.locator("#sessions").waitFor()
      await shot("1-list")
      // Other checks leave newer sessions here, so its first one can stand further down.
      const more = tab.locator("#sessions-more")
      for (let n = 0; n < 10 && !await far.count() && await more.count(); n++) {
        const had = await rows.count()
        await more.click()
        await tab.waitForFunction(had => document.querySelectorAll("#sessions > a").length > had, had)
      }
      await far.first().waitFor()
      const first = await rows.count()
      want((await far.first().innerText()).includes("sparebox"), "no machine on the row")
      want(!await tab.locator("#sessions-not-listed").count(), "the page still says that sessions are left out")
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      await tab.locator("#sessions-more").click()
      await tab.waitForFunction(n => document.querySelectorAll("#sessions > a").length > n, first)
      await tab.goto(path + "?machine=sparebox&why=crashed")
      await far.first().waitFor()
      want(!await tab.locator("#sessions > a:not([id^='session-row-sparebox--'])").count(), "a row of this machine under the other's name")
      await shot("2-machine")
      await tab.goto(path + "?machine=sparebox")
      await far.first().click()
      await tab.waitForURL(/instances\/sparebox\/sessions\/rota$/)
      await act("sparebox-away")
      await tab.goto(path)
      await tab.locator("#sessions-linked-sparebox").waitFor()
      await shot("3-away")
      await act("sparebox-back")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
      await act("sparebox-back").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
