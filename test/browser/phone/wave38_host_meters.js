// How full a machine is (ontic.web.shell.req.host_telemetry), in its sheet, on /instances and in
// a linked machine's drawer, by day, by night and in Tokyo Night at four widths. In sight the
// meters move by themselves, a closed sheet stands still, red comes with words, nothing is
// orange, runs off the page or is smaller than a finger, and the fold stays as they left it.
async (page, {act}) => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const base = page.url(), dir = await page.evaluate(() => window.__onticProofDir)
  const shot = async (name, el) => el.screenshot({path: `${dir}/meters-${name}.png`})
  const flat = () => page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)
  const cpu = el => el.locator("[data-part=cpu] [role=meter]").getAttribute("aria-valuenow")

  for (const look of ["light", "dark", "tokyo-night"]) {
    await page.emulateMedia({colorScheme: look === "light" ? "light" : "dark"})
    if (look === "tokyo-night") await act("look-tokyo-night")
    for (const [width, height] of [[1728, 1000], [1440, 900], [1324, 860], [390, 844], [390, 640]]) {
      const at = why => `${why} at ${width} by ${height} in ${look}`
      const phone = width < 760, strip = phone ? "#threads-machines" : "#rail-machines"
      await page.setViewportSize({width, height})
      await page.goto(new URL(phone ? "/threads" : "/projects", base).href)
      if (phone && !(await page.locator(strip + "-fold").getAttribute("open") !== null)) {
        await page.locator(".phx-connected " + strip + "-fold > summary").click()
      }
      for (const machine of ["homebox", "sparebox"]) {
        const gauge = page.locator(`.phx-connected ${strip}-load-${machine}`)
        const sheet = page.locator(`${strip}-sheet-${machine}`)
        await gauge.click()
        await sheet.locator("details li").first().waitFor()
        await page.waitForTimeout(400)
        const box = await sheet.boundingBox()
        check(box.x >= 0 && box.x + box.width <= width && box.y >= 0 && box.y + box.height <= height + 1, at("The sheet runs off the page"))
        check(await sheet.evaluate(e => e.scrollWidth <= e.clientWidth), at("The sheet scrolls sideways"))
        // Its last line is a scroll away at most.
        await sheet.locator("[data-agents]").scrollIntoViewIfNeeded()
        const end = await sheet.locator("[data-agents]").boundingBox()
        check(end.y + end.height <= box.y + box.height, at("The end of the sheet is out of reach"))
        await sheet.locator("h2").first().scrollIntoViewIfNeeded()
        const words = await sheet.innerText()
        if (machine === "sparebox") {
          for (const said of ["Work waits for the CPU", "Work waits for memory", "29.8 / 32 GB", "(7)", "2 more"])
            check(words.includes(said), at("Not said: " + said))
        } else check(!words.includes("Work waits"), at("A calm machine says that work waits"))
        const [turn, inks] = await sheet.evaluate(e => {
          const probe = document.createElement("i")
          probe.style.color = "var(--o-turn)"
          e.append(probe)
          const turn = getComputedStyle(probe).color
          probe.style.color = "var(--o-turn-ink)"
          const ink = getComputedStyle(probe).color
          probe.remove()
          const meters = [...e.querySelectorAll("[data-meters] *")]
          return [[turn, ink], meters.flatMap(m => [getComputedStyle(m).color, getComputedStyle(m).backgroundColor])]
        })
        check(!inks.some(c => turn.includes(c)), at("A meter is orange"))
        if (phone) for (const row of await sheet.locator("details a, details summary").all())
          check((await row.boundingBox()).height >= 44, at("A row is under 44 px"))
        await shot(`sheet-${machine}-${look}-${width}${height === 640 ? "-low" : ""}`, page)
        await page.keyboard.press("Escape")
        await sheet.waitFor({state: "hidden"})
      }
      check(await flat(), at("Scrolls sideways"))

      await page.goto(new URL("/instances", base).href)
      const mine = page.locator(".phx-connected #instance-meters")
      await mine.locator("details li").first().waitFor()
      await mine.scrollIntoViewIfNeeded()
      check(await flat(), at("/instances scrolls sideways"))
      await shot(`instances-${look}-${width}${height === 640 ? "-low" : ""}`, page)
      await page.goto(new URL("/instances?tab=machines&item=sparebox", base).href)
      const drawer = page.locator(".phx-connected #peer-sheet")
      await drawer.locator("[data-meters]").waitFor()
      await drawer.locator("details li").first().waitFor()
      await page.waitForTimeout(400)
      check(await drawer.evaluate(e => e.scrollWidth <= e.clientWidth), at("The drawer scrolls sideways"))
      await shot(`drawer-${look}-${width}${height === 640 ? "-low" : ""}`, page)
    }
  }
  await act("look-back")
  await page.emulateMedia({colorScheme: "light"})
  await page.setViewportSize({width: 1440, height: 900})

  // It moves in sight, and what they folded stays folded.
  await page.goto(new URL("/instances", base).href)
  const mine = page.locator(".phx-connected #instance-meters")
  await mine.locator("details summary").click()
  const first = await cpu(mine)
  await page.waitForFunction(was => document.querySelector("#instance-meters [data-part=cpu] [role=meter]").ariaValueNow !== was, first, {timeout: 12_000})
  check(await mine.locator("details").getAttribute("open") === null, "A reading opened the fold again")

  // A closed sheet stands still, and opened again it moves on.
  await page.goto(new URL("/projects", base).href)
  const gauge = page.locator(".phx-connected #rail-machines-load-homebox"), sheet = page.locator("#rail-machines-sheet-homebox")
  await gauge.click()
  await sheet.locator("[data-part=cpu] [role=meter]").waitFor()
  await page.evaluate(() => {
    window.__moves = 0
    new MutationObserver(() => { window.__moves++ }).observe(document.querySelector("#rail-machines-sheet-homebox"), {subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ["aria-valuenow"]})
  })
  await page.waitForFunction(() => window.__moves > 0, null, {timeout: 12_000})
  await page.keyboard.press("Escape")
  await sheet.waitFor({state: "hidden"})
  await page.waitForTimeout(500)
  await page.evaluate(() => { window.__moves = 0 })
  await page.waitForTimeout(7_000)
  check(await page.evaluate(() => window.__moves) === 0, "A closed sheet is still drawn")
}
