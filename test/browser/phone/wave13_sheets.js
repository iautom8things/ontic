// Phone sheets (docs/design/STYLE.md, Phone sheets) on the signed-in triage
// fixture: the panel beside a thread shows on the tap before the server answers, opens at 64
// percent and drags to 92, the back gesture closes it and leaves the page,
// a back, Escape, a tap outside or a drag down while the server is slow
// cancels it, its row for what the thread started opens the workbench in its
// place, a reload steps back over the sheet's entry, and a picker opens a fit
// sheet of 44 px rows with a check on the current value that the arrows, Home
// and End move through. The fixture needs a worker the thread started and a
// picker on /agents/new.
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const el = selector => page.locator(selector)
  const opened = selector => page.waitForFunction(s => {
    const e = document.querySelector(s)
    return e?.dataset.state === "open" && !e.classList.contains("phx-click-loading")
  }, selector)
  const gone = selector => page.waitForFunction(s => {
    const e = document.querySelector(s)
    return !e || !e.checkVisibility({visibilityProperty: true})
  }, selector)
  // The server knows it too: the button in the header opens again.
  const absent = selector => page.waitForFunction(s => document.querySelector(s).dataset.state === "closed" &&
    document.querySelector("#workbench-toggle").getAttribute("aria-expanded") === "false", selector)
  const height = selector => el(selector).evaluate(e => e.getBoundingClientRect().height)
  await page.setViewportSize({width: 390, height: 844})
  const thread = page.url()
  await page.goto(thread)
  await el(".phx-connected #workbench-toggle").waitFor()

  // The tap shows it in the same task, before any reply.
  const tap = await page.evaluate(() => {
    document.querySelector("#workbench-toggle").click()
    const standIn = document.querySelector("#panel-opening")
    return {display: getComputedStyle(standIn).display, real: document.querySelector("#thread-workbench").dataset.state === "open"}
  })
  check(tap.display !== "none" && !tap.real, "The workbench waited on the server " + JSON.stringify(tap))
  await opened("#thread-workbench")
  check(!await el("#panel-opening").isVisible(), "The stand-in stayed under the workbench")
  const medium = await height("#thread-workbench") / 844
  check(Math.abs(medium - 0.64) < 0.02, "The workbench at " + medium.toFixed(2) + ", not 64 percent")
  check(await height("#thread-workbench > [data-sheet-grab]") === 44, "Grab bar not 44 px")

  // Back closes it and the thread stays.
  await page.evaluate(() => history.back())
  await gone("#thread-workbench")
  await page.waitForTimeout(200)
  check(page.url() === thread && await el("#thread-header").count() === 1, "Back left the thread")

  // A back, Escape, a tap outside or a drag down while the server is slow
  // closes the stand-in,
  // the workbench closes itself when it lands, and no entry is left behind.
  // Past 3 s, with focus gone from its button, closing a slow workbench still
  // returns focus to its button.
  await page.evaluate(() => {
    window.__handed = false
    new MutationObserver(() => {
      if (document.querySelector("#thread-workbench[data-handoff]")) window.__handed = true
    }).observe(document.body, {subtree: true, childList: true, attributes: true})
    liveSocket.enableLatencySim(1700)
  })
  try {
    for (const how of ["drag", "back", "Escape", "outside"]) {
      await page.evaluate(() => { window.__handed = false })
      await el("#workbench-toggle").click()
      await el("#panel-opening").waitFor()
      const shown = await height("#panel-opening") / 844
      check(Math.abs(shown - 0.64) < 0.02, "The stand-in showed at " + shown.toFixed(2) + " before " + how)
      if (how === "back") await page.evaluate(() => history.back())
      else if (how === "Escape") await page.keyboard.press("Escape")
      else if (how === "outside") await page.mouse.click(195, 120)
      else {
        // Its bar moves up with it, so a press on where the bar was lands on the sheet below it.
        await el("#panel-opening").evaluate(e => Promise.all(e.getAnimations().map(a => a.finished)))
        const bar = await el("#panel-opening > [data-sheet-grab]").boundingBox()
        await page.mouse.move(bar.x + bar.width / 2, bar.y + bar.height / 2)
        await page.mouse.down()
        await page.mouse.move(bar.x + bar.width / 2, bar.y + 400, {steps: 6})
        await page.mouse.up()
      }
      await gone("#panel-opening")
      await page.waitForFunction(() =>
        !document.querySelector("#panel-opening").classList.contains("phx-click-loading"))
      await absent("#thread-workbench")
      check(!await page.evaluate(() => window.__handed), "The workbench opened after " + how + " during the wait")
      check(!await page.evaluate(() => history.state?.onticSheet), how + " during the wait left an entry")
      check(page.url() === thread, how + " during the wait left the thread")
    }
    await el("#workbench-toggle").click()
    await page.evaluate(() => document.activeElement?.blur())
    await opened("#thread-workbench")
    await page.keyboard.press("Escape")
    await gone("#thread-workbench")
    const focus = await page.evaluate(() => document.activeElement?.id)
    check(focus === "workbench-toggle", "A slow workbench returned focus to " + focus)
    await absent("#thread-workbench")
  } finally {
    await page.evaluate(() => liveSocket.disableLatencySim())
  }
  await page.waitForFunction(() => !history.state?.onticSheet)

  // The grab bar drags it to 92.
  await el("#workbench-toggle").click()
  await opened("#thread-workbench")
  const grab = await el("#thread-workbench > [data-sheet-grab]").boundingBox()
  await page.mouse.move(grab.x + grab.width / 2, grab.y + grab.height / 2)
  await page.mouse.down()
  await page.mouse.move(grab.x + grab.width / 2, grab.y - 120, {steps: 6})
  await page.mouse.up()
  await page.waitForFunction(() => document.querySelector("#thread-workbench").getBoundingClientRect().height / 844 > 0.88)

  // What the thread started stands in the workbench, and Activity leads there in one tap.
  await el("#workbench-panel-tabs-logs").click()
  await opened("#thread-inspector")
  // Something waits in the Ledger, so Logs leads there.
  await el("#inspector-tabs-evidence").click()
  await el("#activity-started").click()
  await opened("#thread-workbench")
  await gone("#thread-inspector")
  await gone("#evidence-drawer")
  await el("#lineage-running a[data-lineage*='worker:']").first().waitFor()
  await page.evaluate(() => history.back())
  await page.waitForFunction(() => document.querySelector("#thread-workbench").dataset.state === "closed")
  await page.waitForFunction(() => !history.state?.onticSheet)
  check(page.url() === thread, "Back from the workbench left the thread")

  // A reload with the panel open steps back over its entry.
  await el("#workbench-toggle").click()
  await opened("#thread-workbench")
  check(await page.evaluate(() => !!history.state?.onticSheet), "The workbench pushed no entry")
  await page.reload()
  await el(".phx-connected #workbench-toggle").waitFor()
  await page.waitForFunction(() => !history.state?.onticSheet)
  check(page.url() === thread, "The reload's step back left the thread")

  // A picker is a fit sheet of 44 px rows with a check on the current one.
  await page.goto(thread.replace(/\/chat\/.*$/, "/agents/new"))
  const trigger = el(".phx-connected [data-picker] button[id$='-button']").first()
  await trigger.waitFor()
  const id = (await trigger.getAttribute("id")).replace(/-button$/, "")
  await trigger.click()
  await opened("#" + id + "-sheet")
  const rows = await el("#" + id + "-sheet [data-choices] > button").evaluateAll(rows =>
    rows.map(r => ({h: r.getBoundingClientRect().height, on: r.getAttribute("aria-current") === "true"})))
  check(rows.length && rows.every(r => r.h >= 44), "Picker rows under 44 px")
  check(rows.filter(r => r.on).length === 1, "Picker marks no current value")
  const focused = () => page.evaluate(() => document.activeElement?.id)
  await page.waitForFunction(s => document.activeElement === document.querySelector(s),
    "#" + id + "-sheet [aria-current=true]")
  const ids = await el("#" + id + "-sheet [data-choices] > button").evaluateAll(rows => rows.map(r => r.id))
  const start = ids.indexOf(await focused())
  await page.keyboard.press("ArrowDown")
  check(await focused() === ids[(start + 1) % ids.length], "ArrowDown did not move the picker")
  await page.keyboard.press("End")
  check(await focused() === ids[ids.length - 1], "End did not reach the last choice")
  await page.keyboard.press("Home")
  check(await focused() === ids[0], "Home did not reach the first choice")
  check(await height("#" + id + "-sheet") <= 844 * 0.65, "Picker sheet past 64 percent")
  check(!await el("#" + id + "-menu").isVisible(), "Picker opened its desk menu")
  await page.evaluate(() => history.back())
  await gone("#" + id + "-sheet")
}
