// Run with playwright-cli run-code at 1440 px on a page that shows the rail.
// It drags the rail's edge, checks the bounds, the keys and the reset, and
// that a reload keeps the width (ontic.web.shell.req.rail_width).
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
  try {
    await edge.dblclick()
    const rest = await width()

    await drag(100)
    expect(await width() === rest + 100, "a drag right adds 100 px to the rail")
    await page.reload()
    await page.waitForSelector(".phx-connected")
    await page.waitForFunction(() => document.getElementById("rail-width-handle").ariaValueNow > 0)
    expect(await width() === rest + 100, "a reload keeps the width")

    await drag(900)
    expect(await width() === 480, "the rail stops at 480 px")
    await drag(-900)
    expect(await width() === 260, "the rail stops at 260 px")

    await edge.focus()
    await page.keyboard.press("ArrowRight")
    expect(await width() === 276, "Arrow Right adds 16 px")
    await page.keyboard.press("Enter")
    expect(await width() === rest, "Enter gives the rail its own width back")
    return "rail resize: ok"
  } finally {
    await page.evaluate(() => localStorage.removeItem("ontic:rail-width"))
  }
}
