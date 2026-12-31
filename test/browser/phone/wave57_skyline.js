// What was finished under a row in the last day, as eight bars at the end of its second line: one
// size and one column down the list, and never in the way of the name (ontic.web.shell.req.skyline).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-skyline")

  for (const look of ["dark", "light", "tokyo-night"]) {
    if (look === "tokyo-night") await act("look-tokyo-night")
    for (const width of [296, 480, 390]) {
      const phone = width === 390, at = width + "-" + look
      const list = phone ? "#main" : "#rail"
      const tab = await page.context().browser().newPage({
        storageState, viewport: phone ? {width, height: 1700} : {width: 1440, height: 1800},
        colorScheme: look === "light" ? "light" : "dark", hasTouch: phone, deviceScaleFactor: 1
      })
      tab.setDefaultTimeout(10000)
      tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
      try {
        await tab.addInitScript(width => localStorage.setItem("ontic:rail-width", width), phone ? 296 : width)
        await tab.goto(new URL(phone ? "/threads" : "/projects", page.url()).href)
        await tab.waitForSelector(".phx-connected " + list + " [data-skyline]")
        await tab.waitForTimeout(500)
        const rows = await tab.evaluate(list => [...document.querySelectorAll(list + " a[data-thread-row]")]
          .filter(row => row.checkVisibility() && row.querySelector("[data-skyline]")).map(row => {
            const svg = row.querySelector("[data-skyline] svg").getBoundingClientRect()
            const name = row.querySelector(".o-row-name") || row.querySelector("[data-name]")
            const box = name?.getBoundingClientRect(), end = row.getBoundingClientRect().right
            // What the picture may not lie on: the words of its line, and the row's counts and marks.
            const marks = "[data-meta] *, [data-stamp], [data-word], [data-tone], [data-tokens], [data-guarded], [data-unread], .o-row-active button, .o-row-count button"
            const under = [...row.parentElement.querySelectorAll(marks)].filter(el => {
              const r = el.getBoundingClientRect()
              return r.width > 1 && r.right > svg.left + .5 && r.left < svg.right + 3 && r.bottom > svg.top + 1 && r.top < svg.bottom - 1
            })
            return {
              name: name?.textContent.trim().split("\n")[0].slice(0, 24), size: [svg.width, svg.height], x: svg.left, end,
              whole: Number.isInteger(svg.left), below: !box || svg.top >= box.top,
              level: row.querySelector("[data-skyline]").dataset.skyline, under: under.length,
              label: row.querySelector("[data-skyline]").getAttribute("aria-label"), at: [svg.left, svg.top]
            }
          }), list)
        const rail = phone ? 0 : await tab.evaluate(() => Math.round(document.querySelector("#rail").getBoundingClientRect().right))
        await tab.screenshot({path: proof + "/skyline-" + at + ".png", ...(phone ? {} : {clip: {x: 0, y: 0, width: rail, height: 1500}})})
        if (rows.length < 10) misses.push(at + " draws " + rows.length + " of 10 rows")
        for (const row of rows) {
          if (String(row.size) !== "39,13") misses.push(at + " " + row.name + " is " + row.size)
          if (!row.whole) misses.push(at + " " + row.name + " stands at " + row.at)
          if (row.under) misses.push(at + " " + row.name + " lies on its line's words")
        }
        // Two counts need more room than the column leaves.
        const columns = [...new Set(rows.filter(row => row.name !== "Dredging plan").map(row => row.x))]
        if (columns.length !== 1) misses.push(at + " columns " + JSON.stringify(rows.map(row => [row.name, row.x])))
        if (await tab.locator(list + " a[data-thread-row]", {hasText: "Winter rota"}).locator("[data-skyline]").count()) misses.push(at + " draws nothing finished")
      } catch (error) { misses.push(at + ": " + error.message.slice(0, 300)) }
      await tab.close()
    }
    if (look === "tokyo-night") await act("look-back")
  }

  // On a project's page each row has a scale of its own, so both draw their one bar in full.
  await act("seed-skyline-project")
  for (const colorScheme of ["dark", "light"]) for (const width of [1440, 390]) {
    const at = "project-" + width + "-" + colorScheme
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height: 1000}, colorScheme, hasTouch: width === 390})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    try {
      await tab.goto(new URL("/projects/triage", page.url()).href)
      const pictures = tab.locator(".phx-connected #project-threads-open [data-skyline]")
      await pictures.nth(1).waitFor()
      await tab.waitForTimeout(500)
      await pictures.first().scrollIntoViewIfNeeded()
      const rows = await pictures.evaluateAll(all => all.map(el => {
        const svg = el.querySelector("svg").getBoundingClientRect()
        const heights = [...el.querySelectorAll("rect")].slice(1).map(rect => rect.getAttribute("height"))
        return {size: svg.width + "," + svg.height, x: svg.left, level: el.dataset.skyline, heights: heights.join()}
      }))
      await tab.screenshot({path: proof + "/skyline-" + at + ".png"})
      if (rows.some(row => row.size !== "39,13" || row.heights !== "13")) misses.push(at + " " + JSON.stringify(rows))
      if (new Set(rows.map(row => row.x)).size !== 1) misses.push(at + " columns " + JSON.stringify(rows))
      if (rows.map(row => row.level).sort().join() !== "1,3") misses.push(at + " levels " + JSON.stringify(rows))
      if (await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)) misses.push(at + " scrolls sideways")
    } catch (error) { misses.push(at + ": " + error.message.slice(0, 300)) }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
