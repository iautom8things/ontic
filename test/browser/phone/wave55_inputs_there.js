// The Backfill tab of a project on a linked machine finds and imports the sessions there and adds a
// source, and the Handover tab takes a missed question (ontic.web.project.req.linked_inputs).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(12000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/inputs-there-" + name + "-" + at + ".png"})
    }
    const open = async name => {
      await tab.goto(new URL("/instances/sparebox/projects/cedar?tab=" + name, page.url()).href)
      await tab.locator(".phx-connected #remote-project").first().waitFor()
      await tab.waitForTimeout(800)
    }
    const fits = async what => want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), what + " scrolls sideways")
    try {
      await act("seed-inputs-there")
      await open("backfill")
      await shot("1-open")
      await tab.locator("#bf-scan").click()
      await tab.locator("#bf-list-millbox").waitFor()
      await shot("2-sessions")
      await fits("the list of sessions")
      want(await tab.locator("#bf-sessions-elsewhere").count() === 0, "a link for both domains reads that sessions are missing")
      const [, own] = await Promise.all([tab.locator("#bf-list-sparebox").count(), tab.locator("[id^=bf-open-thread-]").count()])
      want(own === 3, "Open as thread is not on the machine's own three sessions alone")
      await tab.locator("#bf-import").click()
      await tab.locator("#bf-import-status").getByText("Importing 2 of 3").waitFor()
      await tab.locator("#bf-import-status").scrollIntoViewIfNeeded()
      await shot("3-importing")
      await tab.locator("#bf-import-status").getByText("Imported 3 sessions").waitFor()
      await tab.locator("#bf-kind-artifacts").click()
      await tab.locator("#bf-source-value").fill("/nowhere/at/all")
      await tab.locator("#bf-add").click()
      await tab.locator("#bf-source-error").waitFor()
      want(await tab.locator("#bf-source-value").inputValue() === "/nowhere/at/all", "the refused folder is not kept")
      await tab.locator("#bf-source-value").fill("/quay/rope-papers")
      await tab.locator("#bf-add").click()
      await tab.locator("#bf-source-2").getByText("rope-papers").waitFor()
      await tab.locator("#hs-sources").scrollIntoViewIfNeeded()
      await shot("4-sources")
      await fits("the list of sources")
      await act("seed-inputs-alone")
      await open("backfill")
      await tab.locator("#bf-scan").click()
      await tab.locator("#bf-list-sparebox").waitFor()
      want(await tab.locator("#bf-sessions-elsewhere").count() === 1, "a link for one domain does not read where the others are")
      await shot("5-one-domain")
      await act("seed-inputs-handover")
      await open("handover")
      await tab.locator("#missed-text").fill("Who has the key of the crane?")
      await tab.locator("#missed-text").scrollIntoViewIfNeeded()
      await shot("6-missed")
      await tab.locator("#add-missed").click()
      await tab.locator("#hs-missed-lamp").getByText("1 added").waitFor()
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
