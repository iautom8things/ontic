// With nothing waiting the workbench says what its thread is about: tickets, pull requests, what
// changed in its folder, and a few facts (ontic.web.threads.req.thread_info).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-lineage")
  await act("seed-thread-info")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const phone = width === 390, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/info-" + name + "-" + at + ".png"})
    }
    const open = async title => {
      await tab.goto(new URL("/chat/harbor-crew?workbench=all", page.url()).href)
      const href = await tab.locator("#workbench-lineage a[data-lineage]", {hasText: title}).getAttribute("data-phone-href")
      await tab.goto(new URL(href + "?workbench=all", page.url()).href)
      await tab.locator("#thread-workbench[data-state=open] #workbench-about").waitFor()
      await tab.waitForTimeout(500)
    }
    try {
      await open("Rebuild the quay scheduler")
      const list = tab.locator("#workbench-list")
      await tab.locator("#workbench-changes").waitFor()
      want(await tab.locator("#workbench-tickets a").count() === 3, "not a few tickets")
      want(await tab.locator("#workbench-pulls button[data-item]").count() === 2, "not both pull requests")
      want(await list.evaluate(el => el.scrollWidth <= el.clientWidth), "the list scrolls sideways")
      const id = new URL(tab.url()).pathname.split("/").pop()
      await shot("1-busy")
      if (phone) { await list.evaluate(el => el.scrollTo(0, 10000)); await shot("2-below") }
      await tab.locator("#workbench-tickets-all").click()
      await tab.locator("#workbench-tickets a").nth(3).waitFor()
      await tab.goto(new URL("/instances/sparebox/chat/" + id + "?workbench=all", page.url()).href)
      for (const part of ["tickets", "pulls", "changes", "about"]) await tab.locator("#workbench-" + part).waitFor()
      want(await tab.locator("#workbench-tickets").evaluate(el => getComputedStyle(el).borderTopWidth) === "0px", "a line stands over the first section")
      const far = await list.innerText()
      want(!far.includes("Prune the roses"), "a work link names a personal ticket")
      want(!/\/(tmp|srv|home)\//.test(far), "a linked thread shows a path")
      await shot("4-linked")
      await act("sparebox-away")
      await tab.locator("#workbench-away", {hasText: "Last heard"}).waitFor()
      want(!await tab.locator("#thread-meters", {hasText: "Work waits"}).count(), "a machine out of reach alarms")
      await list.evaluate(el => el.scrollTo(0, 0))
      want(await tab.locator("#workbench-tickets a").count() === 3, "the tickets went away with the machine")
      await shot("5-linked-open-as-it-went")
      await act("sparebox-back")
      await open("Weekly crane rota")
      want(!await tab.locator("#workbench-tickets, #workbench-pulls, #workbench-changes").count(), "a quiet thread has an empty section")
      await shot("3-quiet")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
