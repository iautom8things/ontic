// A linked machine's projects go by their names in the sidebar and on Projects, and their rows have
// a menu (ontic.web.shell.req.federated_views, ontic.web.threads.req.new_thread).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-linked-projects")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const phone = width === 390, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/linked-projects-" + name + "-" + at + ".png"})
    }
    const go = async () => {
      await tab.goto(new URL("/projects", page.url()).href)
      await tab.locator(".phx-connected #peer-project-row-sparebox--larch").waitFor()
    }
    try {
      await go()
      await shot("1-projects")
      if (!phone) {
        const row = tab.locator("#peer-project-sparebox--larch")
        await row.scrollIntoViewIfNeeded()
        // Every project row stands as high as this machine's own and starts at the same edge.
        const boxes = await tab.locator("[id^=nav-projects-], [id^=peer-project-]:not([id^=peer-project-row-])")
          .evaluateAll(els => els.map(el => el.getBoundingClientRect()).map(b => [b.x, b.width, b.height].map(Math.round).join()))
        want(boxes.length > 4 && new Set(boxes).size === 1, "project rows differ: " + boxes.join(" "))
        console.log("rows", boxes[0])
        await shot("2-sidebar")
        want((await row.innerText()).includes("The larch"), "no name")
        await row.click({button: "right"})
        await tab.locator("#rail-ctx-project-new", {hasText: "New thread in The larch"}).waitFor()
        await shot("3-menu")
        await tab.keyboard.press("Escape")
        await tab.locator("#peer-project-sparebox--rose-garden").click({button: "right"})
        await tab.locator("#rail-ctx-copy-slug").waitFor()
        want(!await tab.locator("#rail-ctx-project-new").count(), "an opened project offers a thread")
        await tab.keyboard.press("Escape")
        await tab.locator("#nav-projects-cedar").click({button: "right"})
        await tab.locator("#rail-ctx-project-new").click()
        await tab.locator("#new-thread-peer-sparebox").waitFor()
        await shot("4-where")
        await go()
      }
      await tab.locator("#projects-filter input").first().fill("larch")
      await tab.locator("#peer-project-row-sparebox--quarry").waitFor({state: "detached"})
      want(await tab.locator("#peer-project-row-sparebox--larch").count() === 1, "the filter lost its match")
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      // A project's tabs stop under the phone's title bar. One on a linked machine has the same strip.
      await tab.goto(new URL("/projects/cedar", page.url()).href)
      await tab.locator(".phx-connected #project-tabs").waitFor()
      const [bar, tabs] = await tab.evaluate(() => {
        document.querySelector("[data-page]").style.minHeight = "300vh"
        document.querySelector("#main").scrollTop = 900
        return ["#page-bar", "#project-tabs"].map(id => document.querySelector(id).getBoundingClientRect()).map(b => [b.top, b.bottom])
      })
      want(phone ? Math.abs(tabs[0] - bar[1]) <= 1 && bar[1] > 40 : tabs[0] === 0, "tabs at " + tabs + ", title bar at " + bar)
      await shot("5-tabs")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
