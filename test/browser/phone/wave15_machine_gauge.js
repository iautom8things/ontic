// The machine strip's load gauge (ontic.web.shell.req.machine_strip) in the
// rail at 1440 px and on /threads at 390 px: the gauge opens its sheet with no
// reply from the server, a second click and Escape close it with focus back on
// the gauge, a click outside closes it, it never filters the list, the name filters
// and leaves the gauge in place, and on the phone both are 44 px tall with no
// sideways scroll. On /threads the strip starts behind one line, a tap opens it, a
// reload keeps it open, and folded again it still shows the picked machine. The fixture's sparebox runs at 1.8 times its cores.
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  for (const [width, height, path, strip] of [[1440, 900, "/projects", "#rail-machines"], [390, 844, "/threads", "#threads-machines"]]) {
    const at = why => why + " at " + width
    const name = page.locator(strip + "-pick-sparebox"), gauge = page.locator(strip + "-load-sparebox")
    const sheet = page.locator(strip + "-sheet-sparebox")
    const box = async el => await el.boundingBox()
    const closed = async why => {
      await sheet.waitFor({state: "hidden"})
      check(await gauge.getAttribute("aria-expanded") === "false", at("Still expanded after " + why))
    }
    const focused = async why => {
      await closed(why)
      check(await gauge.evaluate(e => e === document.activeElement), at("No focus back on the gauge after " + why))
    }
    await page.setViewportSize({width, height})
    await page.goto(new URL(path, page.url()).href)
    if (width < 760) {
      const line = page.locator(".phx-connected " + strip + "-fold > summary")
      await line.waitFor()
      check(await gauge.isHidden(), at("The machines start open"))
      check((await box(line)).height === 44, at("The machines' line is not 44 px tall"))
      await line.click()
      await gauge.waitFor()
      // The browser says that the fold moved a moment after it did.
      await page.waitForFunction(() => localStorage.getItem("ontic:machines") === "open")
      await page.reload()
      await gauge.waitFor()
      await name.click()
      await page.locator(strip + "-pick-sparebox[aria-pressed=true]").waitFor()
      await line.click()
      await page.locator(strip + " [aria-pressed=false]").first().waitFor({state: "hidden"})
      check(await name.isVisible(), at("The fold hid the picked machine"))
      await name.click()
      await name.waitFor({state: "hidden"})
      await line.click()
    }
    await page.locator(".phx-connected " + strip + "-load-sparebox").waitFor()

    await page.evaluate(() => liveSocket.enableLatencySim(3000))
    try {
      await gauge.click()
      await sheet.waitFor({timeout: 1000})
    } finally {
      await page.evaluate(() => liveSocket.disableLatencySim())
    }
    check(await gauge.getAttribute("aria-expanded") === "true", at("Not expanded"))
    check((await sheet.innerText()).includes("1.80×"), at("No multiple in the sheet"))
    check(await page.locator(strip + " [aria-pressed=true]").count() === 0, at("The gauge filtered the list"))
    await page.waitForTimeout(400)
    const open = await box(sheet)
    check(open.x >= 0 && open.x + open.width <= width && open.y + open.height <= height + 1, at("The sheet runs off the page"))
    await page.keyboard.press("Escape")
    await focused("Escape")
    if (width > 760) {
      await gauge.click()
      await sheet.waitFor()
      await gauge.click()
      await focused("a second click")
    }
    await gauge.click()
    await sheet.waitFor()
    await page.waitForTimeout(400)
    await page.mouse.click(width - 20, 100)
    await closed("a click outside")

    const before = await box(gauge)
    await name.click()
    await page.locator(strip + "-pick-sparebox[aria-pressed=true]").waitFor()
    check(await sheet.isHidden(), at("The name opened the sheet"))
    check(JSON.stringify(await box(gauge)) === JSON.stringify(before), at("The filter moved the gauge"))
    await name.click()
    await page.locator(strip + "-pick-sparebox[aria-pressed=false]").waitFor()

    const tall = width > 760 ? 28 : 44
    for (const el of [name, gauge]) check((await box(el)).height === tall, at("Not " + tall + " px tall"))
    check(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), at("Scrolls sideways"))
  }
}
