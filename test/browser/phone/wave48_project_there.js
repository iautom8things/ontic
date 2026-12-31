// A project that a linked machine has too shows that machine's boards and artifacts beside its own
// (ontic.web.project.req.boards_there, ontic.artifacts.project_there).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-project-there")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/project-there-" + name + "-" + at + ".png"})
    }
    const path = new URL("/projects/cedar", page.url()).href
    try {
      await tab.goto(path + "?tab=tickets")
      await tab.locator("#project-tickets").waitFor()
      await tab.waitForTimeout(800)
      await shot("1-board")
      await tab.locator("#boards-there-line a").click()
      const board = tab.locator("#linked-board-sparebox--quay")
      await board.getByText("58 open, 212 closed").waitFor()
      const top = await tab.locator("#boards-there").evaluate(el => el.getBoundingClientRect().top)
      want(top >= 40 && top < height, "the link does not lead to the boards: " + Math.round(top))
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      await shot("2-there")
      await tab.goto(path)
      await tab.locator("#artifacts-toggle", {hasText: "4"}).waitFor()
      await tab.locator("#artifacts-toggle").click()
      const theirs = tab.locator("#artifact-row-sparebox--n-cedar-1")
      await theirs.waitFor()
      const order = await tab.locator("#artifacts-rows > li").evaluateAll(all => all.map(el => el.innerText.split("\n")[0]))
      want(order.join() === "Crane inspection,Berth plan for spring,Rope order,Tide tables", "the order: " + order.join())
      await shot("3-artifacts")
      await theirs.locator("button").first().click()
      await tab.locator("#artifacts-preview").getByText("worn on the north side").waitFor()
      await shot("4-preview")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
