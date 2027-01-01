// Decisions as a tab beside a thread (ontic.web.threads.req.panel_decisions): what waits and what was
// answered, on this machine and on a linked one, in the workbench's place under the same tab row.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-answered-there")
  const review = "/chat/" + process.env.ONTIC_REVIEW_THREAD

  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1966, 1000], [1440, 900], [1000, 800]]) {
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    let at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const el = (selector, opts) => tab.locator(selector, opts)
    const box = selector => el(selector).evaluate(el => { const {x, y, width, height} = el.getBoundingClientRect(); return [x, y, width, height].map(Math.round).join() })
    const shot = async name => { await tab.waitForTimeout(400); await tab.screenshot({path: proof + "/decisions-" + name + "-" + at + ".png"}) }
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      await tab.waitForTimeout(900)
      if (!await el("#thread-workbench[data-state=open]").count()) await el("#workbench-toggle").click()
      await el("#thread-workbench[data-state=open]").waitFor()
      // It glides in, and a browser with no screen can hold that back for a while.
      await tab.waitForTimeout(100)
      await tab.waitForFunction(() => !document.getElementById("thread-workbench").getAnimations().length)
      await tab.waitForTimeout(300)
    }
    // The row stands still. Which tab has its name decides how long it is.
    const start = async selector => (await box(selector)).split(",").filter((_, n) => n !== 2).join()
    // No tab is cut, and none lies under the buttons at the right.
    const row = async what => {
      const cut = await el("#panel-tabs button span.truncate").evaluateAll(all => all.filter(el => el.clientWidth > 4 && el.scrollWidth > el.clientWidth).map(el => el.innerText))
      want(!cut.length, what + " cuts these tabs: " + cut)
      const covered = await el("#panel-tabs button").evaluateAll(all => all.filter(el => {
        const b = el.getBoundingClientRect()
        return [b.left + 3, b.right - 3].some(x => !el.contains(document.elementFromPoint(x, b.y + b.height / 2)))
      }).map(el => el.innerText))
      want(!covered.length, what + " covers these tabs: " + covered)
      const under = await el(".o-panel-acts button, [data-panel-head] button").evaluateAll(all => all.filter(el => el.checkVisibility({visibilityProperty: true})).filter(el => {
        const b = el.getBoundingClientRect()
        return [b.left + 2, b.right - 2].some(x => !el.contains(document.elementFromPoint(x, b.y + b.height / 2)))
      }).map(el => el.id))
      want(!under.length, what + " covers these buttons: " + under)
    }
    try {
      for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
        at = where + "-" + width + "-" + colorScheme
        await open(path)
        const place = await box("#thread-workbench"), tabs = await start("#panel-tabs"), text = await box("#thread-col")
        want(await el("#panel-tabs-decisions [data-dot]").isVisible(), "no dot while one waits")
        await el("#panel-tabs-decisions").click()
        await el("#decision-rows li").nth(1).waitFor()
        await tab.waitForTimeout(300)
        const now = [await box("#thread-workbench"), await start("#panel-tabs"), await box("#thread-col")].join(" ")
        want(now === [place, tabs, text].join(" "), "moved from " + [place, tabs, text].join(" ") + " to " + now)
        want((await el("#decision-asks").innerText()).includes("Send date"), "what waits is not first")
        const done = await el("#decision-rows li").allInnerTexts()
        want(done.length === 2 && done[0].includes("Rounding") && done[1].includes("Paper size"), "answered reads " + done.join(" | "))
        want(!await el("#workbench-list :is(#thread-meters, #workbench-lineage)").filter({visible: true}).count(), "parts of the workbench show under Decisions")
        want(await el("#workbench-list").evaluate(el => el.scrollWidth <= el.clientWidth), "the list scrolls sideways")
        await row("Decisions")
        await shot("1-list")
        await el("#decision-rows li button").first().click()
        const card = el("#thread-workbench section[id*=decision-ask-]:visible").first()
        await card.getByText("Your choice").waitFor()
        await shot("2-card")
        await el("#panel-tabs-work").click()
        await el("#workbench-back", {hasText: "All decisions"}).waitFor({state: "detached"})
        await el("#workbench-rows li, #thread-workbench section[id*=decision-ask-]:visible").first().waitFor()
        want(!await card.getByText("Your choice").isVisible().catch(() => false), "Workbench shows the answered card")
        await el("#panel-tabs-decisions").click()
        await card.getByText("Your choice").waitFor()
        await el("#workbench-back").click()
        await el("#decision-rows li").nth(1).waitFor()
      }
      // The narrowest card, and the diff with its three buttons over it.
      at = width + "-" + colorScheme
      await tab.evaluate(() => localStorage.setItem("ontic:workbench-width", "360"))
      await open("/chat/invoice-desk")
      await row("the narrow workbench with one that waits")
      await shot("4-narrow-waits")
      await open(review)
      await row("the narrow workbench")
      await el("#panel-tabs-logs, #inspector-toggle").filter({visible: true}).first().click()
      await el("#inspector-tabs-diff").click()
      await el("#diff-file-0").waitFor()
      await tab.waitForTimeout(300)
      want(await el("#diff-refresh").isVisible(), "the diff has no Refresh")
      await row("the narrow diff")
      await shot("3-narrow")
      await tab.evaluate(() => localStorage.removeItem("ontic:workbench-width"))
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw new Error(misses.join("; "))
}
