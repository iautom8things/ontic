// Projects lists the repositories of a linked machine that no project there tracks, and a row opens
// the sheet of a repository here (ontic.web.project.req.linked_repos).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-repos-there")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/repos-there-" + name + "-" + at + ".png"})
    }
    try {
      await tab.goto(new URL("/projects", page.url()).href)
      await tab.locator(".phx-connected #projects-q").first().waitFor()
      await tab.waitForTimeout(800)
      await tab.evaluate(() => (document.querySelector("#peer-repos") || document.querySelector("#peer-projects"))?.scrollIntoView({block: "end"}))
      await shot("1-list")
      const row = tab.locator("#peer-repo-row-sparebox-id-crane-logs")
      await row.waitFor()
      want(await tab.locator("[id^=peer-repo-row-sparebox-]").count() === 3, "not three repos of sparebox")
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      await row.click()
      await tab.locator("#repo-sheet-facts").getByText("night desk").waitFor()
      want(await tab.locator("#repo-sheet-machine").innerText() === "sparebox", "the sheet does not name the machine")
      want(!await tab.locator("#repo-sheet-path").count(), "the sheet has a folder")
      await shot("2-sheet")
      await tab.locator("#repo-track").click()
      await tab.getByText("sparebox could not track that repo.").first().waitFor()
      want(await tab.locator("#repo-track").isEnabled(), "a refused tap leaves the button off")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
