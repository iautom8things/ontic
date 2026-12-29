// The commands at a thread's right edge go when the pointer leaves, also after a click on the grip
// and after a key that moves nothing, and stay for a reader who moves by Tab
// (ontic.web.threads.req.edge_commands).
async page => {
  const misses = []
  const tab = await page.context().browser().newPage({
    viewport: {width: 1440, height: 900}, storageState: await page.context().storageState()
  })
  tab.setDefaultTimeout(10000)
  tab.on("pageerror", error => misses.push("page error: " + error.message.slice(0, 200)))
  const out = () => tab.locator("#thread-commands").evaluate(el => el.hasAttribute("data-out"))
  const away = async () => { await tab.mouse.move(700, 450); await tab.mouse.move(690, 440) }
  const step = async (name, open, run) => {
    await tab.goto(page.url())
    await tab.waitForSelector(".phx-connected #thread-commands-grip", {state: "attached"})
    await tab.waitForTimeout(400)
    await away()
    await run()
    await tab.waitForTimeout(900)
    if (await out() !== open) misses.push(name + ": the strip is " + (open ? "gone" : "still there"))
  }
  const clickGrip = async () => {
    const box = await tab.locator("#thread-commands-grip").boundingBox()
    await tab.mouse.move(box.x + box.width / 2, box.y + box.height / 2)
    await tab.mouse.down()
    await tab.mouse.up()
    await tab.waitForTimeout(600)
    if (!await out()) misses.push("a click on the grip does not open the strip")
  }

  await step("the pointer rests and leaves", false, async () => {
    await tab.mouse.move(1430, 450)
    await tab.waitForTimeout(500)
    if (!await out()) misses.push("a pointer that rests at the edge does not open the strip")
    await away()
  })
  await step("a click on the grip", false, async () => { await clickGrip(); await away() })
  for (const key of ["Shift", "Meta", "Control", "a"]) {
    await step("a click on the grip, then " + key, false, async () => {
      await clickGrip()
      await tab.keyboard.press(key)
      await away()
    })
  }
  // A frame takes the pointer's moves, so the page hears only that it left the strip.
  await step("the pointer leaves onto a frame", false, async () => {
    await clickGrip()
    const box = await tab.locator("#thread-commands-strip").boundingBox()
    await tab.evaluate(right => {
      const frame = document.createElement("iframe")
      frame.sandbox = ""
      frame.srcdoc = "<p>A widget</p>"
      frame.style.cssText = "position:fixed;inset:0 auto 0 0;z-index:99;width:" + right + "px"
      document.body.append(frame)
    }, Math.floor(box.x) - 1)
    await tab.waitForTimeout(200)
    await tab.mouse.move(box.x - 60, box.y + 40)
  })
  await step("Tab from the grip", true, async () => {
    await tab.evaluate(() => {
      const grip = document.getElementById("thread-commands-grip")
      const stops = [...document.querySelectorAll("a[href], button, input, textarea, [tabindex='0']")].filter(el => el.checkVisibility({visibilityProperty: true}))
      stops[stops.indexOf(grip) - 1].focus()
    })
    for (const _ of ["the grip", "the first command"]) {
      await tab.keyboard.press("Tab")
      await tab.waitForTimeout(100)
    }
    if (!await tab.evaluate(() => document.activeElement.closest("#thread-commands-strip"))) misses.push("Tab does not reach the commands")
    await tab.keyboard.press("Shift")
    await away()
  })
  await step("Tab after a click on the grip", true, async () => {
    await clickGrip()
    await tab.keyboard.press("Tab")
    await away()
  })
  await tab.close()
  if (misses.length) throw Error(misses.join("; "))
}
