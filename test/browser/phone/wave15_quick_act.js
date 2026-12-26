// The orange count as a button (ontic.web.shell.req.quick_act) in the rail at
// 2016 px and on /threads at 390 px: it sits right over the count its row
// draws, opens the dialog with the page unmoved, a tap outside shuts it, as do
// Escape and Close with focus back on the count, the arrows pass over an item, an answer
// brings the next, and the row beside the count still opens its thread. The
// fixture's Release desk holds two decisions and a held call.
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const proof = await page.evaluate(() => window.__onticProofDir)
  const theme = choice => page.evaluate(choice => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice}})), choice)
  const row = "thread-row-release-desk"
  const count = page.locator("#act-" + row), sheet = page.locator("#shell-quick-act-sheet")
  const place = page.locator("#shell-quick-act-place")
  let left = 3

  for (const [width, height, path] of [[2016, 1149, "/chat/ontic-pm"], [390, 844, "/threads"]]) {
    const at = why => why + " at " + width
    const shot = name => page.screenshot({path: proof + "/quick-act-" + width + "-" + name + ".png"})
    const open = async () => {
      await count.click()
      await sheet.waitFor()
      await page.waitForTimeout(400)
    }
    const closed = async why => {
      await sheet.waitFor({state: "detached"})
      check(new URL(page.url()).pathname === path, at("Left the page after " + why))
      if (why !== "a tap outside") check(await count.evaluate(e => e === document.activeElement), at("No focus back on the count after " + why))
    }
    await page.setViewportSize({width, height})
    await page.goto(new URL(path, page.url()).href)
    await page.locator(".phx-connected #act-" + row).waitFor()
    await theme("dark")

    const over = await count.boundingBox(), under = await page.locator("#" + row + "-count").boundingBox()
    for (const side of ["x", "y", "width", "height"])
      check(Math.abs(over[side] - under[side]) < 0.6, at("The count's button sits off its count by " + side))
    check(await count.innerText() === String(left), at("Wrong count"))
    if (width > 760) {
      await count.hover()
      await page.waitForTimeout(200)
      await shot("hover-dark")
    }

    await open()
    const box = await sheet.boundingBox()
    check(box.x >= 0 && box.x + box.width <= width && box.y >= 0 && box.y + box.height <= height + 1, at("The dialog runs off the page"))
    check(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), at("Scrolls sideways"))
    check(await place.innerText() === "1 of " + left, at("Wrong place"))
    check(await page.evaluate(() => !document.activeElement.matches("[data-intent]:not([data-intent=tertiary])")), at("Focus opened on a button that acts"))
    await shot("dark")
    await theme("light")
    await shot("light")
    await theme("dark")

    await page.keyboard.press("Escape")
    await closed("Escape")
    await open()
    await page.mouse.click(width / 2, 12)
    await closed("a tap outside")
    await open()
    await page.locator("#shell-quick-act-after").click()
    await place.filter({hasText: "2 of " + left}).waitFor()
    await shot("next-dark")
    await page.locator("#shell-quick-act-before").click()
    await place.filter({hasText: "1 of " + left}).waitFor()

    if (width > 760) {
      await page.locator("#shell-quick-act-note").fill("After the last import")
      await sheet.locator("[id$='-opt-0']").click()
      left--
      await place.filter({hasText: "1 of " + left}).waitFor()
      await page.locator("#toast-info-text", {hasText: "Decision recorded: Ship tonight."}).waitFor()
      await count.filter({hasText: String(left)}).waitFor()
      await shot("answered-dark")
      check(new URL(page.url()).pathname === path, at("Left the page after an answer"))
    }
    await page.locator("#shell-quick-act-close").click()
    await closed("Close")

    if (width < 760) {
      await open()
      await sheet.locator("[id$='-approve']").click()
      await sheet.locator("[id$='-opt-1']").click()
      await sheet.waitFor({state: "detached"})
      await count.waitFor({state: "detached"})
      check(new URL(page.url()).pathname === path, at("Left the page after the last answer"))
      await shot("empty-dark")
    }
    await page.locator("#" + row + " [data-name]").first().click()
    await page.waitForURL("**/chat/release-desk")
  }
}
