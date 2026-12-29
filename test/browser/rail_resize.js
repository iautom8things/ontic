// Run with playwright-cli run-code at 1440 px on a page that shows the rail.
// It drags the rail's edge, checks the bounds, the keys and the reset, and
// that a reload keeps the width from the first paint, and that the reset holds from
// page to page (ontic.web.shell.req.rail_width).
async page => {
  const width = () => page.evaluate(() => document.getElementById("rail").offsetWidth)
  const expect = (ok, what) => { if (!ok) throw new Error(what) }
  const edge = page.locator("#rail-width-handle")
  const drag = async dx => {
    const box = await edge.boundingBox()
    const x = box.x + box.width / 2, y = box.y + 300
    await page.mouse.move(x, y)
    await page.mouse.down()
    await page.mouse.move(x + dx, y, {steps: 6})
    await page.mouse.up()
  }
  // The widths the rail is drawn at, from the page's first frame on.
  await page.addInitScript(() => {
    window.railWidths = []
    const frame = () => {
      const now = document.getElementById("rail")?.offsetWidth
      if (now && window.railWidths.at(-1) !== now) window.railWidths.push(now)
      requestAnimationFrame(frame)
    }
    requestAnimationFrame(frame)
  })
  try {
    await edge.dblclick()
    const rest = await width()

    await drag(100)
    expect(await width() === rest + 100, "a drag right adds 100 px to the rail")
    await page.reload()
    await page.waitForSelector(".phx-connected")
    await page.waitForFunction(() => document.getElementById("rail-width-handle").ariaValueNow > 0)
    expect(await width() === rest + 100, "a reload keeps the width")
    const drawn = await page.evaluate(() => window.railWidths)
    expect(drawn.length === 1, "a reload draws the rail at one width, not " + drawn)

    await drag(900)
    expect(await width() === 480, "the rail stops at 480 px")
    await drag(-900)
    expect(await width() === 260, "the rail stops at 260 px")

    await edge.focus()
    await page.keyboard.press("ArrowRight")
    expect(await width() === 276, "Arrow Right adds 16 px")
    await page.keyboard.press("Enter")
    expect(await width() === rest, "Enter gives the rail its own width back")

    await drag(100)
    await edge.dblclick()
    const kept = await page.evaluate(() => localStorage.getItem("ontic:rail-width"))
    expect(kept === null, "a double click forgets the kept width")
    for (const place of ["#nav-artifacts", "#nav-workers"]) {
      await page.click(place)
      await page.waitForFunction(at => location.pathname === new URL(document.querySelector(at).href).pathname, place)
      await page.waitForTimeout(500)
      expect(await width() === rest, "a double click's reset holds on " + place)
    }
    return "rail resize: ok"
  } finally {
    await page.evaluate(() => localStorage.removeItem("ontic:rail-width"))
  }
}
