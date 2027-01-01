// Run with playwright-cli run-code on a thread with a weekly or monthly limit.
async page => {
  const thread = page.locator("#thread")
  const drawer = page.locator("#thread-inspector")
  const layout = () => thread.evaluate(el => ({
    width: el.getBoundingClientRect().width,
    margin: parseFloat(getComputedStyle(el).marginInlineEnd)
  }))
  const split = await page.evaluate(() => matchMedia("(min-width: 70rem)").matches)
  const before = await layout()
  if (before.margin !== 0) throw Error("Closed Inspector reserves space")

  // On the phone the ring is thread More's Usage row.
  const phone = !await page.locator("#toolbar-rings").isVisible()
  const more = page.locator("#thread-more[data-state=open]")
  if (phone) {
    await page.locator("#thread-more-toggle").click()
    await more.waitFor()
  }
  const rings = page.locator("#toolbar-rings:visible, #usage-rings:visible")
  await rings.locator("[data-window]").first().waitFor()
  const headroom = await rings.evaluate(strip => {
    const top = Math.max(0, strip.getBoundingClientRect().top)
    const tracks = strip.querySelectorAll('[data-window="7d"], [data-window="30d"]')
    return Array.from(tracks, track => {
      const svg = track.ownerSVGElement.getBoundingClientRect()
      if (svg.top < top) throw Error("Ring extends above its strip")
      return track.getBoundingClientRect().top - svg.top
    })
  })
  if (!headroom.length || Math.min(...headroom) < 1) throw Error("Missing or clipped outer ring")
  // On the phone the workbench's button leads to it, and the back gesture closes the sheet
  // (docs/design/STYLE.md, Phone sheets).
  // On the desk the tab Logs or, where the panel floats, the header's button does.
  const toggle = page.locator(phone ? "#workbench-toggle" : "#workbench-toggle:visible, #panel-tabs-logs").first()
  if (phone) {
    await rings.locator("button").first().click()
    await drawer.waitFor()
    if (await more.count()) throw Error("More stayed open over the Inspector")
    await page.evaluate(() => history.back())
    await drawer.waitFor({state: "hidden"})
  }

  const results = []
  for (const close of split ? ["Close", "Escape", "key"] : [phone ? "Back" : "Close", "Escape"]) {
    await toggle.click()
    if (phone) await page.locator("#workbench-panel-tabs-logs").click()
    await drawer.waitFor()
    const open = await layout()
    // From 1280 px the thread's commands stand beside it.
    const strip = await thread.evaluate(() => parseFloat(document.documentElement.style.getPropertyValue("--o-side-end")) || 0)
    const expected = split ? (await drawer.boundingBox()).width + strip : 0
    if (open.margin !== expected || open.width !== before.width - expected)
      throw Error("Incorrect Inspector split")
    if (close === "Escape") await page.keyboard.press("Escape")
    else if (close === "key") await page.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
    else if (close === "Back") await page.evaluate(() => history.back())
    else await page.locator("#inspector-close").click()
    await drawer.waitFor({state: "hidden"})
    const after = await layout()
    if (after.margin !== 0 || after.width !== before.width)
      throw Error(close + " left an Inspector column")
    results.push({close, open, after})
  }
  // A hidden sheet can outlive the close event.
  const hiddenMargin = await thread.evaluate(el => {
    const sheet = document.createElement("div")
    sheet.className = "o-inspector"
    sheet.hidden = true
    document.body.append(sheet)
    const margin = getComputedStyle(el).marginInlineEnd
    sheet.remove()
    return margin
  })
  if (hiddenMargin !== "0px") throw Error("Hidden Inspector reserves space")
  return {headroom, results}
}
