// The sidebar's gauge and the Machine section say the same of a load (ontic.platform.host_load):
// calm at 1.5 times the cores, busy and not red at 2.5, and red with words above 3. The CPU is at
// 75 percent in all of them. The tick of the gauge stands where busy begins.
async (page, {act}) => {
  const misses = [], base = page.url(), dir = await page.evaluate(() => window.__onticProofDir)
  const loads = [["1.5", "calm", "quiet", "Calm"], ["2.5", "warm", "ink", "Busy"], ["3.4", "hot", "stuck", "Work waits for the CPU"]]
  await act("seed-machine-section")
  for (const [load, band, tone, word] of loads) {
    await act("load-" + load)
    for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
      const phone = width === 390, at = [load, width, colorScheme].join("-")
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      const shot = what => page.screenshot({path: `${dir}/load-${what}-${at}.png`})
      const strip = phone ? "#threads-machines" : "#rail-machines"
      await page.emulateMedia({colorScheme})
      await page.setViewportSize({width, height})
      const go = path => page.goto(new URL(path, base).href)

      await go(phone ? "/threads" : "/instances")
      const gauge = page.locator(`.phx-connected ${strip}-load-homebox`)
      if (phone) {
        // The browser remembers a list that was opened once.
        const line = page.locator(".phx-connected " + strip + "-fold > summary")
        await line.waitFor()
        await page.waitForTimeout(400)
        if (!await gauge.isVisible()) await line.click()
      }
      await gauge.waitFor()
      if (phone) { await shot("strip"); await gauge.click() }
      const section = page.locator(phone ? strip + "-sheet-homebox" : ".phx-connected #instance-meters")
      await section.locator("[data-agent]").first().waitFor()
      if (!phone) await section.scrollIntoViewIfNeeded()
      await page.waitForTimeout(400)
      want(await gauge.locator("[data-load=" + band + "]").count() === 1, "the gauge is not " + band)
      want((await gauge.innerText()).includes(load + "0×"), "the gauge has another figure")
      want(await section.locator("[data-pressure=" + tone + "]").count() === 1, "the section is not " + tone)
      const words = await section.innerText()
      want(words.includes(word), "not said: " + word)
      want(words.includes("The load is " + load + "0×."), "the section does not say why")
      const [fill, tick] = await gauge.evaluate(el => ["[data-fill]", "[data-tick]"].map(of => el.querySelector(of).getBoundingClientRect()))
      want(fill.right > tick.left === (band !== "calm"), "the bar and its tick say something else")
      want(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "scrolls sideways")
      await shot("section")

      await go("/chat/lamp-room")
      await page.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      if (phone) {
        if (await page.locator("#workbench-toggle").isVisible()) await page.locator("#workbench-toggle").click()
        else {
          await page.locator("#thread-more-toggle").click()
          await page.locator("#thread-more-workbench").click()
        }
      }
      const line = page.locator("#thread-workbench[data-state=open] #thread-meters-line")
      await line.waitFor()
      await line.scrollIntoViewIfNeeded()
      await page.waitForTimeout(400)
      want(await line.locator("[data-pressure=" + tone + "]").count() === 1, "the thread's line is not " + tone)
      want((await line.innerText()).includes(band === "calm" ? "CPU 7" : "Load " + load + "0×"), "the line does not say why")
      await shot("line")
    }
  }
  await act("load-back")
  if (misses.length) throw Error(misses.join("\n"))
}
