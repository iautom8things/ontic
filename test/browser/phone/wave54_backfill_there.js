// The Backfill tab of a project on a linked machine shows its run and its digest, and a merge there
// has an Undo that says what it takes back (ontic.web.project.req.linked_backfill).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-backfill-there")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/backfill-there-" + name + "-" + at + ".png"})
    }
    try {
      await tab.goto(new URL("/projects/cedar?tab=backfill", page.url()).href)
      await tab.locator(".phx-connected #backfill").first().waitFor()
      await shot("0-here")
      want(await tab.locator("#backfill-on-sparebox").count() === 1, "the page here does not lead there")
      await tab.goto(new URL("/instances/sparebox/projects/cedar?tab=backfill", page.url()).href)
      await tab.locator(".phx-connected #remote-project").first().waitFor()
      await tab.waitForTimeout(800)
      await shot("1-run")
      await tab.locator("#hs-backfill").waitFor()
      want(await tab.locator("#retry-part-1").count() === 1, "no Retry on the failed part")
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      const merge = tab.locator("#digest-merge-node-ana-ana-2")
      await merge.scrollIntoViewIfNeeded()
      await shot("2-digest")
      await merge.click()
      await tab.locator("#hs-toast").getByText("puts 6 facts back").waitFor()
      const box = await tab.locator("#hs-toast-undo").boundingBox()
      want(box && box.y > 0 && box.y + box.height <= height, "Undo is out of sight")
      want(!await merge.count(), "the merged pair is still offered")
      await shot("3-merged")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
