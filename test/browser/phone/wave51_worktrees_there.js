// The Worktrees tab of a project that a linked machine has too shows that machine's worktrees below
// its own, and a tap reaches that machine (ontic.web.project.req.worktrees_there).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-worktrees-there")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/worktrees-there-" + name + "-" + at + ".png"})
    }
    try {
      await tab.goto(new URL("/projects/cedar?tab=worktrees", page.url()).href)
      await tab.locator(".phx-connected #worktrees").first().waitFor()
      await tab.waitForTimeout(800)
      await shot("1-open")
      const there = tab.locator("#worktrees-there-sparebox")
      await there.getByText("feat/crane-rota").first().waitFor()
      want(await there.locator("[id*='worktree-remove-quay-rope-order']").count() === 1, "no Remove on the idle worktree")
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      await there.scrollIntoViewIfNeeded()
      await shot("2-there")
      await there.locator("[id*='worktree-remove-quay-rope-order']").click()
      await there.getByText("holds changes that no commit has").waitFor()
      await there.getByText("holds changes that no commit has").scrollIntoViewIfNeeded()
      await shot("3-refused")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
