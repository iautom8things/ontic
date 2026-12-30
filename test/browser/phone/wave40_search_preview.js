// A found message shows more of itself before it is opened: beside the list, which keeps its place,
// and in a narrow window under its row (ontic.web.shell.req.palette_preview).
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState(), origin = new URL(page.url()).origin
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [1000, 760], [800, 760], [390, 844]]) {
    const phone = width === 390, beside = width >= 960, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, colorScheme, viewport: {width, height},
      isMobile: phone, hasTouch: phone, reducedMotion: "reduce"})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    const shot = name => tab.screenshot({path: proof + "/preview-" + name + "-" + at + ".png"})
    try {
      await tab.goto(origin + "/instances")
      await tab.locator("[data-phx-main].phx-connected").waitFor()
      const row = n => tab.locator("#palette-messages-on-other-machines-" + n)
      await tab.keyboard.press("ControlOrMeta+k")
      await tab.waitForFunction(() => document.activeElement?.id === "palette-query")
      const list = () => tab.evaluate(() => {
        const {left, top, width} = document.getElementById("palette-form").getBoundingClientRect()
        return [left, top, width].map(Math.round).join()
      })
      await tab.waitForTimeout(400)
      const before = await list()
      const query = tab.locator("#palette-query")
      await query.fill("lantern")
      await row(1).waitFor()
      await tab.waitForTimeout(400)
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "something is wider than the window")
      if (beside) {
        const preview = tab.locator("#palette-preview")
        for (let n = 0; n < 40 && await row(0).getAttribute("aria-selected") !== "true"; n++) await tab.keyboard.press("ArrowDown")
        await preview.getByText("Jump to turn 12").waitFor()
        want(await preview.getByText("Is the north pier dark tonight?").isVisible(), "what they asked is not there")
        want(await list() === before, "the list moved: " + before + " to " + await list())
        const [box, dialog] = await tab.evaluate(() => ["palette-preview", "palette"].map(id => document.getElementById(id).getBoundingClientRect().toJSON()))
        want(box.right <= dialog.right + 1 && box.left >= dialog.left + 500 && dialog.right <= width, "the preview is not inside Search")
        await shot("beside")
        await tab.keyboard.press("ArrowDown")
        want(await preview.getByText("Old pier").isVisible() && await preview.getByRole("link", {name: "Open"}).isVisible(), "an older build's row has no preview")
        // A row without one leaves the list alone.
        await query.fill("workers")
        await preview.waitFor({state: "hidden"})
        want(await list() === before, "the list moved as the preview went")
        await query.fill("lantern")
        await preview.getByText("Jump to turn 12").waitFor()
        await tab.keyboard.press("Enter")
      } else {
        const preview = row(0).locator("[data-preview]"), head = row(0).locator("> a, > button").first()
        const press = target => phone ? target.tap() : target.click()
        want(!await preview.isVisible(), "a preview is open by itself")
        await press(head)
        await preview.waitFor()
        want(new URL(tab.url()).pathname === "/instances", "the first tap left the page")
        const button = preview.getByRole("link", {name: "Jump to turn 12"})
        want(!phone || (await button.boundingBox()).height >= 44, "the button is lower than 44 px")
        await button.scrollIntoViewIfNeeded()
        await shot("below")
        await press(head)
        await preview.waitFor({state: "hidden"})
        await press(head)
        await press(button)
      }
      await tab.waitForURL(/harbor-lights\?find=lantern/)
    } catch (error) {
      misses.push(at + " " + error.message.split("\n")[0])
      await shot("missed").catch(() => {})
    }
    await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
