// In full screen the workbench's list stands at the left of the open item, where there is room for it
// (ontic.web.threads.req.workbench_rail).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  await act("seed-workbench-rail")
  const chat = new URL("/chat/rope-walk", page.url()).href
  // 1203 and 1204 px are where the questions about a card get a place of their own, 923 and 924 the rail.
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1728, 1080], [1440, 900], [1204, 800], [1203, 800], [924, 800], [923, 800], [390, 844]]) {
    if (colorScheme === "dark" && ![1440, 390].includes(width)) continue
    const phone = width === 390, at = width + "-" + colorScheme, rail = width >= 924, three = width >= 1204
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    // Each has a browser of its own, since it keeps the choice.
    const context = await page.context().browser().newContext({viewport: {width, height}, storageState: await page.context().storageState(), colorScheme, hasTouch: phone, reducedMotion: "reduce"})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(300)
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/rail-" + name + "-" + at + ".png"})
    }
    const full = tab.locator("#thread-workbench[data-fullscreen=true]"), item = tab.locator("#thread-workbench[data-state=open] .o-workbench-item:not([hidden])")
    const list = tab.locator("#workbench-list"), toggle = tab.locator("#workbench-rail-toggle")
    const box = what => tab.locator(what).evaluate(el => { const {left, right, top, bottom, width} = el.getBoundingClientRect(); return {left, right, top, bottom, width} })
    const railed = async (on, what) => {
      await tab.waitForTimeout(150)
      want(await list.isVisible() === on, "the rail is " + (on ? "away " : "there ") + what)
      if (await toggle.isVisible()) want(await toggle.getAttribute("aria-pressed") === String(on), "its button is wrong " + what)
      want(await tab.locator("#workbench-list :text-is('Needs you') ~ * , #workbench-count").evaluateAll(all => all.length) > 0, "no count " + what)
      const counts = await tab.locator("#workbench-count, #workbench-rail-count").evaluateAll(all => all.filter(el => el.getClientRects().length).map(el => el.id))
      want(counts.join() === (on ? "workbench-rail-count" : "workbench-count"), "the count stands at " + counts + " " + what)
      want(await tab.evaluate(() => { const el = document.getElementById("workbench-body"); return el.scrollWidth <= el.clientWidth && document.documentElement.scrollWidth <= innerWidth }), "scrolls sideways " + what)
    }
    try {
      await tab.goto(chat)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await act("ask-workbench")
      const marks = tab.locator("#entries section[data-marker][data-status=pending]")
      await marks.first().waitFor()
      await tab.waitForTimeout(800)
      if (phone) await tab.locator("#workbench-toggle").tap()
      else await tab.locator("#workbench-toggle:visible, #panel-tabs-work").first().click()
      await tab.locator("#workbench-rows button").first().waitFor()
      await tab.waitForTimeout(500)
      const place = () => tab.evaluate(() => [...document.querySelectorAll("#entries section[data-marker]")].map(el => { const r = el.getBoundingClientRect(); return [r.left, r.width, r.height] }).flat())
      const start = await place(), oldest = await tab.locator("#workbench-rows button").first().getAttribute("id")
      await tab.locator("#workbench-full").click()
      await full.waitFor()
      await item.waitFor()
      want(await tab.locator("#" + oldest).getAttribute("aria-current") === "true", "full screen starts not on what waits longest")
      await railed(rail, "at first")
      want((await place()).every((x, n) => Math.abs(x - start[n]) < 0.05), "the thread behind it took another width")
      await shot("1-first")
      want(await tab.locator("#workbench-back").isVisible() === !rail, "All items beside the rail")
      if (rail) {
        const is = await box("#workbench-list"), panel = await box("#thread-workbench"), card = await item.evaluate(el => { const {left, right} = el.querySelector("section").getBoundingClientRect(); return {left, right} })
        want(Math.abs(is.width - 320) <= 1 && Math.abs(is.left - panel.left) <= 1.5 && Math.abs(is.bottom - panel.bottom) <= 1.5, "the rail stands at " + JSON.stringify(is))
        want(card.left >= is.right && card.right <= panel.right, "the card lies under the rail")
        const names = await list.locator("button[aria-current=true]").count()
        want(names === 1, names + " rows are marked")
        await tab.locator("#workbench-rows button").nth(1).click()
        await tab.locator("#workbench-rows li:nth-child(2) button[aria-current=true]").waitFor()
        await tab.locator("#workbench-rows button").first().click()
        await tab.locator("#workbench-rows li:nth-child(1) button[aria-current=true]").waitFor()
      } else {
        await tab.locator("#workbench-back").click()
        await list.waitFor()
        await tab.locator("#workbench-rows button").first().click()
        await item.waitFor()
        await railed(false, "after All items")
      }

      // The questions about the card.
      const ask = item.locator("[data-card-chat]")
      await ask.getByRole("button", {name: "Ask about this"}).click()
      await ask.locator("textarea[name=question]").waitFor()
      await railed(three, "with the questions open")
      await shot("2-questions")
      if (rail && !three) {
        await toggle.click()
        await railed(true, "brought back by hand")
        await toggle.click()
        await railed(false, "put away again")
      }
      await ask.getByRole("button", {name: "Hide the questions"}).click()
      await railed(rail, "after the questions")

      if (rail) {
        await toggle.click()
        await railed(false, "after its button")
        want(await tab.evaluate(() => document.activeElement?.id) === "workbench-rail-toggle", "the button lost the focus")
        await shot("3-away")
        await tab.reload()
        await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
        await marks.first().waitFor()
        await tab.waitForTimeout(500)
        await marks.first().locator("> button").click()
        await item.waitFor()
        await tab.waitForTimeout(400)
        await tab.locator("#workbench-full").click()
        await full.waitFor()
        await railed(false, "after a new load")
        await toggle.click()
        await railed(true, "shown again")
        // A dropped line keeps it.
        await tab.evaluate(() => new Promise(done => { liveSocket.disconnect(() => { liveSocket.connect(); done() }) }))
        await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
        await tab.waitForTimeout(800)
        await railed(true, "after a dropped line")
      }
      await tab.locator("#thread-workbench").focus()
      await tab.keyboard.press("Escape")
      await tab.locator("#thread-workbench[data-state=open]:not([data-fullscreen])").waitFor()
      want(await item.count() === 1 && !await list.isVisible(), "Escape does not lead back to the item beside the thread")
      for (const id of await marks.evaluateAll(all => all.map(el => el.id))) {
        await tab.evaluate(id => document.getElementById(id + "-marker").click(), id)
        await item.locator("#wb-" + id).waitFor()
        await item.locator(":is(#wb-" + id + "-opt-0, #wb-" + id + "-deny)").click()
        await tab.waitForSelector("#" + id + ":not([data-status=pending])", {state: "attached"})
      }
      await tab.waitForTimeout(7000)
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("missed").catch(() => {})
    }
    await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
