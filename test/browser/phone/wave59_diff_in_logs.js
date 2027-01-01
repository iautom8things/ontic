// The diff as a tab of Logs (ontic.web.threads.req.panel_tabs): in the workbench's place under the
// same tab row, over the workbench's neighbour in a wide window, and in full screen.
async (page) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const storageState = await page.context().storageState(), misses = []
  const chat = new URL("/chat/" + process.env.ONTIC_REVIEW_THREAD, page.url()).href

  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1966, 1000], [1440, 900], [1000, 800], [390, 844]]) {
    const phone = width === 390, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, isMobile: phone})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const el = selector => tab.locator(selector)
    const box = async selector => { const b = await el(selector).boundingBox(); return [b.x, b.y, b.width, b.height].map(Math.round).join() }
    const shot = async name => { await tab.waitForTimeout(400); await tab.screenshot({path: proof + "/diff-in-logs-" + name + "-" + at + ".png"}) }
    try {
      await tab.goto(chat)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await tab.waitForTimeout(700)
      if (phone) {
        await tab.evaluate(() => document.querySelector("#diff-drawer-toggle").click())
        await el("#diff-file-0").waitFor()
        await shot("1-phone")
        want(!await el("#diff-tabs").isVisible() && await box("#diff-sheet") === "0,0,390,844", "it is not the phone's sheet " + await box("#diff-sheet"))
        await el("#diff-close").tap()
        await el("#diff-sheet").waitFor({state: "detached"})
        await el("#workbench-toggle").tap()
        await el("#workbench-panel-tabs-logs").tap()
        await el("#inspector-tabs").waitFor()
        want(!await el("#inspector-tabs-diff").isVisible(), "the phone's sheet offers Diff")
        continue
      }
      await tab.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
      await el("#inspector-tabs-diff").waitFor()
      await tab.waitForTimeout(400)
      const place = await box("#thread-inspector"), row = await box("#inspector-tabs"), text = await box("#thread-col")
      await shot("1-activity")
      await el("#inspector-tabs-diff").click()
      await el("#diff-file-0").waitFor()
      await tab.waitForTimeout(400)
      want(await box("#diff-sheet") === place, "the card moved from " + place + " to " + await box("#diff-sheet"))
      want(await box("#diff-tabs") === row, "the tabs moved from " + row + " to " + await box("#diff-tabs"))
      want(await box("#thread-col") === text, "the text moved")
      for (const id of ["#diff-refresh", "#diff-wide", "#diff-close", "#diff-tabs", "#diff-scope"])
        want(await el(id).evaluate(el => { const b = el.getBoundingClientRect(); return el.contains(document.elementFromPoint(b.x + b.width / 2, b.y + b.height / 2)) }), id + " is covered")
      want(await el("#diff-sheet").evaluate(el => el.scrollWidth <= el.clientWidth), "the card scrolls sideways")
      const cut = await el("#diff-tabs button span").evaluateAll(all => all.filter(el => el.scrollWidth > el.clientWidth).map(el => el.innerText))
      want(!cut.length, "these tabs are cut off: " + cut)
      await el("#diff-file-0").click()
      await el("#diff-lines-0-3").waitFor()
      await shot("2-diff")
      await el("#diff-tabs-usage").click()
      await el("#thread-inspector").waitFor()
      want(!await el("#diff-sheet").isVisible(), "it shows under Usage")
      await el("#inspector-tabs-diff").click()
      await el("#thread-inspector").waitFor({state: "detached"})
      want(await el("#diff-lines-0-3").isVisible(), "the open file closed")
      await el("#diff-wide").click()
      await tab.waitForTimeout(500)
      want(await box("#diff-sheet") === [12, 12, width - 24, height - 24].join(), "full screen is " + await box("#diff-sheet"))
      want(!await el("#diff-tabs").count(), "full screen has tabs")
      await shot("3-full")
      await el("#diff-wide").click()
      await tab.waitForTimeout(400)
      want(await box("#diff-sheet") === place, "it came back to " + await box("#diff-sheet"))
      await tab.keyboard.press("Escape")
      await el("#diff-sheet").waitFor({state: "detached"})
      want(!await el("#thread-inspector").count(), "Escape left Logs open")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    } finally {
      await tab.close()
    }
  }
  // A linked thread with nothing but the Machine line has the room over it that a heading has.
  const tab = await page.context().browser().newPage({storageState, viewport: {width: 1440, height: 900}})
  try {
    const room = async (path, words) => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.locator(".phx-connected #thread-workbench[data-state=open] " + words).first().waitFor()
      await tab.waitForTimeout(700)
      return tab.evaluate(words => {
        const walk = document.createTreeWalker(document.querySelector("#thread-workbench " + words), NodeFilter.SHOW_TEXT)
        while (walk.nextNode()) if (walk.currentNode.data.trim()) break
        const range = document.createRange()
        range.selectNodeContents(walk.currentNode)
        return Math.round(range.getBoundingClientRect().top - document.getElementById("workbench-list").getBoundingClientRect().top)
      }, words)
    }
    const here = await room("/chat/" + process.env.ONTIC_REVIEW_THREAD, "#workbench-list h3")
    const there = await room("/instances/sparebox/chat/import-log-1440", "#thread-meters-line")
    await tab.screenshot({path: proof + "/machine-alone-1440.png"})
    if (Math.abs(here - there) > 3) misses.push("the Machine line has " + there + " px over it, a heading " + here)
  } catch (error) {
    misses.push("the Machine line: " + error.message.split("\n").slice(0, 3).join(" "))
  } finally {
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
