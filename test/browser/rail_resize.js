// Run with playwright-cli run-code at 1440 px on a page whose rail shows the
// Worker fleet (at least one live worker). It drags both rail handles, checks
// the bounds, the keys and the reset, and that a reload keeps the sizes
// (ontic.web.shell.req.fleet_split, ontic.web.shell.req.rail_width).
async page => {
  const sizes = () => page.evaluate(() => ({
    rail: document.getElementById("rail").offsetWidth,
    fleet: document.getElementById("rail-fleet").offsetHeight,
    chats: document.getElementById("rail-scroll").offsetHeight,
  }))
  const expect = (ok, what) => { if (!ok) throw new Error(what) }
  const split = page.locator("#rail-split-handle"), edge = page.locator("#rail-width-handle")
  const drag = async (handle, dx, dy) => {
    const box = await handle.boundingBox()
    const x = box.x + Math.min(40, box.width / 2), y = box.y + Math.min(300, box.height / 2)
    await page.mouse.move(x, y)
    await page.mouse.down()
    await page.mouse.move(x + dx, y + dy, {steps: 6})
    await page.mouse.up()
  }
  try {
    await edge.dblclick()
    await split.dblclick()
    const rest = await sizes()

    await drag(split, 0, 100)
    await drag(edge, 100, 0)
    const dragged = await sizes()
    expect(dragged.fleet === rest.fleet - 100, "a drag down takes 100 px off the fleet")
    expect(dragged.rail === rest.rail + 100, "a drag right adds 100 px to the rail")

    await page.reload()
    await split.waitFor()
    const kept = await sizes()
    expect(kept.fleet === dragged.fleet && kept.rail === dragged.rail, "a reload keeps both sizes")

    await drag(edge, 900, 0)
    expect((await sizes()).rail === 480, "the rail stops at 480 px")
    await drag(edge, -900, 0)
    expect((await sizes()).rail === 260, "the rail stops at 260 px")

    await split.focus()
    await page.keyboard.press("End")
    expect((await sizes()).fleet === 72, "End leaves the fleet 72 px")
    await page.keyboard.press("ArrowUp")
    expect((await sizes()).fleet === 96, "Arrow Up adds 24 px")
    await page.keyboard.press("Home")
    expect((await sizes()).chats === 120, "Home leaves Chats 120 px")

    await page.keyboard.press("Enter")
    await edge.focus()
    await page.keyboard.press("Enter")
    const reset = await sizes()
    expect(reset.fleet === rest.fleet && reset.rail === rest.rail, "Enter gives both their own size back")
    return "rail resize: ok"
  } finally {
    await page.evaluate(() => {
      localStorage.removeItem("ontic:rail-width")
      localStorage.removeItem("ontic:rail-fleet-height")
    })
  }
}
