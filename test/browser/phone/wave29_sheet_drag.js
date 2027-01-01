// A phone sheet follows the finger on its grab bar (docs/design/STYLE.md, Phone sheets): from full
// to half and back, on a way that leaves the bar, and closed by a drag down, for one sheet after
// another, also over selected text and in a window that was wide when the page loaded. A press on
// Search in the bar drags nothing. The fixture needs Activity in a thread and a picker on /agents/new.
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const el = selector => page.locator(selector)
  const sheet = "#thread-inspector"
  const part = () => el(sheet).evaluate(e => e.getBoundingClientRect().height / innerHeight)
  const settled = async (at, why) => {
    await page.waitForTimeout(600)
    const now = await part()
    check(Math.abs(now - at) < 0.03, why + ": the sheet stands at " + now.toFixed(2) + ", not " + at)
  }
  // The pause before the finger lifts makes it a drag and no flick.
  const drag = async (selector, dy, dx = 0) => {
    const bar = await el(selector + " > [data-sheet-grab]").boundingBox()
    const x = bar.x + bar.width / 2, y = bar.y + bar.height / 2
    await page.mouse.move(x, y)
    await page.mouse.down()
    await page.mouse.move(x + dx, y + dy, {steps: 8})
    await page.waitForTimeout(160)
    const height = (await el(selector).boundingBox()).height
    await page.mouse.up()
    return height
  }
  const open = async () => {
    await el("#workbench-toggle").click()
    await el("#workbench-panel-tabs-logs").click()
    await page.waitForFunction(s => document.querySelector(s)?.dataset.state === "open", sheet)
    await settled(0.92, "It opens")
  }
  const gone = selector => page.waitForFunction(s => {
    const e = document.querySelector(s)
    return !e || getComputedStyle(e).display === "none"
  }, selector)

  await page.setViewportSize({width: 1440, height: 844})
  await page.goto(page.url())
  await el(".phx-connected #thread-info").waitFor()
  await page.setViewportSize({width: 390, height: 844})
  await open()
  await drag(sheet, 190)
  await settled(0.64, "Down for the first time")
  const before = (await el(sheet).boundingBox()).height
  await drag(sheet, -60)
  await settled(0.64, "A short way up")
  const during = await drag(sheet, -150)
  check(Math.abs(during - before - 150) < 3, "Under the finger the sheet grew " + Math.round(during - before) + " of 150 px")
  await settled(0.92, "Up from half")
  await drag(sheet, 190)
  await settled(0.64, "Down from full")
  await drag(sheet, -150, -170)
  await settled(0.92, "Up on a way that leaves the bar")
  await el(sheet).evaluate(e => getSelection().selectAllChildren(e))
  await drag(sheet, 190)
  await settled(0.64, "Down with the text of the sheet selected")
  await drag(sheet, -150)
  await settled(0.92, "Up with the text of the sheet selected")
  await page.evaluate(() => getSelection().removeAllRanges())

  const search = await el("#thread-inspector-search").boundingBox()
  await page.mouse.move(search.x + search.width / 2, search.y + search.height / 2)
  await page.mouse.down()
  await page.mouse.move(search.x, search.y + 200, {steps: 4})
  await page.mouse.up()
  await settled(0.92, "A press on Search")

  await drag(sheet, 620)
  await gone(sheet)
  await open()
  await drag(sheet, -150)
  await settled(0.92, "The same sheet again")
  await drag(sheet, 620)
  await gone(sheet)
  await page.waitForFunction(() => !history.state?.onticSheet)

  await page.goto(page.url().replace(/\/chat\/.*$/, "/agents/new"))
  const trigger = el(".phx-connected [data-picker] button[id$='-button']").first()
  await trigger.waitFor()
  const picker = "#" + (await trigger.getAttribute("id")).replace(/-button$/, "-sheet")
  for (const time of ["first", "second"]) {
    await trigger.click()
    await page.waitForFunction(s => document.querySelector(s)?.dataset.state === "open", picker)
    await page.waitForTimeout(500)
    const whole = (await el(picker).boundingBox()).height
    await drag(picker, 30)
    await page.waitForTimeout(500)
    const back = (await el(picker).boundingBox()).height
    check(Math.abs(back - whole) < 3, "A short drag, the " + time + " time, left the picker at " + back + " of " + whole)
    await drag(picker, whole * 0.7)
    await gone(picker)
  }
}
