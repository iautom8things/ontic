// Handover and Backfill of a project whose PM runs on a linked machine ask that one
// (ontic.web.project.req.ask_pm_there).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-ask-there")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/ask-there-" + name + "-" + at + ".png"})
    }
    try {
      await tab.goto(new URL("/projects/harbor?tab=handover", page.url()).href)
      const field = tab.locator(".phx-connected #missed-text")
      await field.waitFor()
      await field.scrollIntoViewIfNeeded()
      await field.fill("Who signed off the new berth plan?")
      await tab.locator("#add-missed:not([disabled])").click()
      await tab.getByText(/Added/).first().waitFor()
      await shot("1-missed")
      await tab.getByText("Added. Harbor lead on sparebox is looking for the answer.").waitFor()
      await tab.goto(new URL("/projects/cedar?tab=backfill", page.url()).href)
      await tab.locator(".phx-connected #hs-sources").waitFor()
      await tab.locator("#hs-sources").scrollIntoViewIfNeeded()
      await shot("2-sources")
      await tab.locator("#bf-ask-pm").click()
      await tab.getByText("Asked Cedar lead on sparebox. It answers in its thread there.").waitFor()
      await shot("3-asked")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
