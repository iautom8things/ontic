// The last 10 minutes of a machine (ontic.web.shell.req.machine_section), in its sheet, on
// /instances and in a linked machine's drawer, by day, by night and in Tokyo Night at four widths.
// In sight it moves by itself, a closed sheet stands still, red comes with words, nothing is
// orange, runs off the page or is smaller than a finger, and Show more stays as they left it.
async (page, {act}) => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const base = page.url(), dir = await page.evaluate(() => window.__onticProofDir)
  const shot = async (name, el) => el.screenshot({path: `${dir}/meters-${name}.png`})
  const flat = () => page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)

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
        await sheet.locator("[data-agent]").first().waitFor()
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
          for (const said of ["Work waits for memory", "29.8 of 32 GB", "1.80×", "2 more on sparebox"])
            check(words.includes(said), at("Not said: " + said))
          check(words.split("1.80×").length === 2, at("The sheet says the load twice"))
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
        if (phone) for (const row of await sheet.locator("a[data-agent], [data-meters] button").all())
          check((await row.boundingBox()).height >= 44, at("A row is under 44 px"))
        await shot(`sheet-${machine}-${look}-${width}${height === 640 ? "-low" : ""}`, page)
        await page.keyboard.press("Escape")
        await sheet.waitFor({state: "hidden"})
      }
      check(await flat(), at("Scrolls sideways"))

      await page.goto(new URL("/instances", base).href)
      const mine = page.locator(".phx-connected #instance-meters")
      await mine.locator("[data-agent]").first().waitFor()
      await mine.scrollIntoViewIfNeeded()
      check(await flat(), at("/instances scrolls sideways"))
      await shot(`instances-${look}-${width}${height === 640 ? "-low" : ""}`, page)
      await page.goto(new URL("/instances?tab=machines&item=sparebox", base).href)
      const drawer = page.locator(".phx-connected #peer-sheet")
      await drawer.locator("[data-meters]").waitFor()
      await drawer.locator("[data-agent]").first().waitFor()
      await page.waitForTimeout(400)
      check(await drawer.evaluate(e => e.scrollWidth <= e.clientWidth), at("The drawer scrolls sideways"))
      await shot(`drawer-${look}-${width}${height === 640 ? "-low" : ""}`, page)
    }
  }
  await act("look-back")
  await page.emulateMedia({colorScheme: "light"})
  await page.setViewportSize({width: 1440, height: 900})

  // It moves in sight, and what they opened stays open.
  await act("machine-busy")
  await page.goto(new URL("/instances", base).href)
  const mine = page.locator(".phx-connected #instance-meters")
  await mine.getByText("Show 4 more").click()
  await mine.getByText("Gull watch").waitFor()
  const newest = () => document.querySelector("#instance-meters [data-columns=cpu] [data-run]").lastChild.innerHTML
  const first = await page.evaluate(newest)
  await page.waitForFunction(was => document.querySelector("#instance-meters [data-columns=cpu] [data-run]").lastChild.innerHTML !== was, first, {timeout: 20_000})
  check(await mine.getByText("Gull watch").isVisible(), "A reading closed Show more")

  // A closed sheet stands still, and opened again it moves on.
  await page.goto(new URL("/projects", base).href)
  const gauge = page.locator(".phx-connected #rail-machines-load-homebox"), sheet = page.locator("#rail-machines-sheet-homebox")
  await gauge.click()
  await sheet.locator("[data-columns=cpu] [data-run] i").first().waitFor()
  await page.evaluate(() => {
    window.__moves = 0
    new MutationObserver(() => { window.__moves++ }).observe(document.querySelector("#rail-machines-sheet-homebox"), {subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ["style"]})
  })
  await page.waitForFunction(() => window.__moves > 0, null, {timeout: 20_000})
  await page.keyboard.press("Escape")
  await sheet.waitFor({state: "hidden"})
  await page.waitForTimeout(500)
  await page.evaluate(() => { window.__moves = 0 })
  await page.waitForTimeout(16_000)
  check(await page.evaluate(() => window.__moves) === 0, "A closed sheet is still drawn")
  await act("machine-calm")
}
