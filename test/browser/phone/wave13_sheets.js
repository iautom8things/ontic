// Phone sheets (docs/design/STYLE.md, Phone sheets) on the signed-in triage
// fixture: Inspector shows on the tap before the server answers, opens at 64
// percent and drags to 92, the back gesture closes it and leaves the page,
// a back, Escape, a tap outside or a drag down while the server is slow
// cancels it, a worker and its Peek push inside it with Back and an entry
// each, Peek opens at Inspector's detent and its Close all steps back once,
// a reload steps back over the sheet's entry, and a picker opens a fit sheet
// of 44 px rows with a check on the current value that the arrows, Home and
// End move through. The fixture needs a worker with a Peek in Activity and a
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
    return !e || getComputedStyle(e).display === "none"
  }, selector)
  const absent = selector => page.waitForFunction(s => !document.querySelector(s), selector)
  const height = selector => el(selector).evaluate(e => e.getBoundingClientRect().height)
  await page.setViewportSize({width: 390, height: 844})
  const thread = page.url()
  await page.goto(thread)
  await el(".phx-connected #inspector-toggle").waitFor()

  // The tap shows it in the same task, before any reply.
  const tap = await page.evaluate(() => {
    document.querySelector("#inspector-toggle").click()
    const standIn = document.querySelector("#thread-inspector-opening")
    return {display: getComputedStyle(standIn).display, real: !!document.querySelector("#thread-inspector")}
  })
  check(tap.display !== "none" && !tap.real, "Inspector waited on the server " + JSON.stringify(tap))
  await opened("#thread-inspector")
  check(!await el("#thread-inspector-opening").isVisible(), "The stand-in stayed under Inspector")
  const medium = await height("#thread-inspector") / 844
  check(Math.abs(medium - 0.64) < 0.02, "Inspector at " + medium.toFixed(2) + ", not 64 percent")
  check(await height("#thread-inspector > [data-sheet-grab]") === 44, "Grab bar not 44 px")

  // Back closes it and the thread stays.
  await page.evaluate(() => history.back())
  await gone("#thread-inspector")
  await page.waitForTimeout(200)
  check(page.url() === thread && await el("#thread-header").count() === 1, "Back left the thread")

  // A back, Escape, a tap outside or a drag down while the server is slow
  // closes the stand-in,
  // Inspector closes itself when it lands, and no entry is left behind.
  // Past 3 s, with focus gone from Activity, closing a slow Inspector still
  // returns focus to Activity.
  await page.evaluate(() => {
    window.__handed = false
    new MutationObserver(() => {
      if (document.querySelector("#thread-inspector[data-handoff]")) window.__handed = true
    }).observe(document.body, {subtree: true, childList: true, attributes: true})
    liveSocket.enableLatencySim(1700)
  })
  try {
    for (const how of ["drag", "back", "Escape", "outside"]) {
      await page.evaluate(() => { window.__handed = false })
      await el("#inspector-toggle").click()
      await el("#thread-inspector-opening").waitFor()
      const shown = await height("#thread-inspector-opening") / 844
      check(Math.abs(shown - 0.64) < 0.02, "The stand-in showed at " + shown.toFixed(2) + " before " + how)
      if (how === "back") await page.evaluate(() => history.back())
      else if (how === "Escape") await page.keyboard.press("Escape")
      else if (how === "outside") await page.mouse.click(195, 120)
      else {
        // Its bar moves up with it, so a press on where the bar was lands on the sheet below it.
        await el("#thread-inspector-opening").evaluate(e => Promise.all(e.getAnimations().map(a => a.finished)))
        const bar = await el("#thread-inspector-opening > [data-sheet-grab]").boundingBox()
        await page.mouse.move(bar.x + bar.width / 2, bar.y + bar.height / 2)
        await page.mouse.down()
        await page.mouse.move(bar.x + bar.width / 2, bar.y + 400, {steps: 6})
        await page.mouse.up()
      }
      await gone("#thread-inspector-opening")
      await page.waitForFunction(() =>
        !document.querySelector("#thread-inspector-opening").classList.contains("phx-click-loading"))
      await absent("#thread-inspector")
      check(!await page.evaluate(() => window.__handed), "Inspector opened after " + how + " during the wait")
      check(!await page.evaluate(() => history.state?.onticSheet), how + " during the wait left an entry")
      check(page.url() === thread, how + " during the wait left the thread")
    }
    await el("#inspector-toggle").click()
    await page.evaluate(() => document.activeElement?.blur())
    await opened("#thread-inspector")
    await page.keyboard.press("Escape")
    await gone("#thread-inspector")
    const focus = await page.evaluate(() => document.activeElement?.id)
    check(focus === "inspector-toggle", "A slow Inspector returned focus to " + focus)
    await absent("#thread-inspector")
  } finally {
    await page.evaluate(() => liveSocket.disableLatencySim())
  }
  await page.waitForFunction(() => !history.state?.onticSheet)

  // The grab bar drags it to 92.
  await el("#inspector-toggle").click()
  await opened("#thread-inspector")
  const grab = await el("#thread-inspector > [data-sheet-grab]").boundingBox()
  await page.mouse.move(grab.x + grab.width / 2, grab.y + grab.height / 2)
  await page.mouse.down()
  await page.mouse.move(grab.x + grab.width / 2, grab.y - 120, {steps: 6})
  await page.mouse.up()
  await page.waitForFunction(() => document.querySelector("#thread-inspector").getBoundingClientRect().height / 844 > 0.88)

  // A worker pushes inside with Back and an entry, and its Peek over that
  // with one scrim. Back closes Peek, then the worker, then Inspector.
  const row = el("#inspector-workers button").first()
  check(await row.count(), "The fixture has no worker in Activity")
  await row.click()
  await el("#inspector-back").waitFor()
  check(!await el("#inspector-tabs").isVisible(), "Tabs show under a pushed worker")
  const peek = el("#inspector-work [id$='-peek']").first()
  check(await peek.count(), "The fixture's worker has no Peek")
  await peek.click()
  await opened("#worker-peek-drawer")
  await el("#worker-peek-back").waitFor()
  const detents = [await height("#thread-inspector"), await height("#worker-peek-drawer")]
  check(Math.abs(detents[0] - detents[1]) < 4, "Peek opened at " + detents[1] + " px over Inspector at " + detents[0])
  const scrims = await page.evaluate(() =>
    [...document.querySelectorAll(".o-scrim")].filter(s => getComputedStyle(s).display !== "none").length)
  check(scrims === 1, "Peek stacked a second scrim")
  await page.evaluate(() => history.back())
  await gone("#worker-peek-drawer")
  check(await el("#thread-inspector").isVisible(), "Back closed Inspector with Peek")
  check(await el("#inspector-back").isVisible(), "Back after Peek left the worker")
  await page.evaluate(() => history.back())
  await absent("#inspector-back")
  check(await el("#thread-inspector").isVisible(), "Back from the worker closed Inspector")
  check(await el("#inspector-tabs").isVisible(), "Back from the worker hid the tabs")
  await page.evaluate(() => history.back())
  await gone("#thread-inspector")
  check(page.url() === thread, "Back left the thread after Peek")

  // Peek's Close all closes both sheets with one step back.
  await el("#inspector-toggle").click()
  await opened("#thread-inspector")
  await el("#inspector-workers button").first().click()
  await el("#inspector-back").waitFor()
  await el("#inspector-work [id$='-peek']").first().click()
  await opened("#worker-peek-drawer")
  await el("#worker-peek-close-all").click()
  await absent("#worker-peek-drawer")
  await absent("#thread-inspector")
  await page.waitForFunction(() => !history.state?.onticSheet)
  await page.waitForTimeout(400)
  check(page.url() === thread && await el("#thread-header").count() === 1, "Close all left the thread")

  // A reload with Inspector open steps back over its entry.
  await el("#inspector-toggle").click()
  await opened("#thread-inspector")
  check(await page.evaluate(() => !!history.state?.onticSheet), "Inspector pushed no entry")
  await page.reload()
  await el(".phx-connected #inspector-toggle").waitFor()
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
