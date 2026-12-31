// What was finished under a row in the last day, as eight bars at the end of its second line: one
// size and one column down the list, and never in the way of the name (ontic.web.shell.req.skyline).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-skyline")

  for (const look of ["dark", "light", "tokyo-night"]) {
    if (look === "tokyo-night") await act("look-tokyo-night")
    // The sidebar from its narrowest to its widest, then two phones.
    for (const [width, phone] of [[260, false], [320, false], [400, false], [480, false], [390, true], [320, true]]) {
      const at = (phone ? "phone-" : "") + width + "-" + look
      const list = phone ? "#main" : "#rail"
      const tab = await page.context().browser().newPage({
        storageState, viewport: phone ? {width, height: 1700} : {width: 1440, height: 1800},
        colorScheme: look === "light" ? "light" : "dark", hasTouch: phone, deviceScaleFactor: 1
      })
      tab.setDefaultTimeout(10000)
      tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
      try {
        await tab.addInitScript(width => localStorage.setItem("ontic:rail-width", width), phone ? 320 : width)
        await tab.goto(new URL(phone ? "/threads" : "/projects", page.url()).href)
        await tab.waitForSelector(".phx-connected " + list + " [data-skyline]")
        const fold = tab.locator(list + " .o-triage-row", {hasText: "Harbor rebuild"}).locator(".o-row-fold button").first()
        if (await fold.getAttribute("aria-expanded") === "false") await fold.click()
        await tab.locator(list + " a[data-thread-row]", {hasText: "Sort the mooring lines"}).locator("[data-skyline]").waitFor()
        await tab.waitForTimeout(500)
        const measure = () => tab.evaluate(list => [...document.querySelectorAll(list + " a[data-thread-row]")]
          .filter(row => row.checkVisibility() && row.querySelector("[data-skyline]")).map(row => {
            const svg = row.querySelector("[data-skyline] svg").getBoundingClientRect()
            const name = row.querySelector(".o-row-name") || row.querySelector("[data-name]")
            const box = name?.getBoundingClientRect(), end = row.getBoundingClientRect().right
            // What the picture may not lie on: the words of its line, and the row's counts and marks.
            const marks = "[data-meta] *, [data-stamp], [data-word], [data-instance], [data-tone], [data-tokens], [data-guarded], [data-unread], [data-harness-slot], [data-row-main] [data-name] > *, .o-row-active span, .o-row-count button, .o-row-actions button .hero, .o-row-actions button > span"
            const boxes = [...row.parentElement.querySelectorAll(marks)].filter(el => el.checkVisibility()).map(el => [el, el.getBoundingClientRect()]).filter(([el, r]) => {
              // Words for a screen reader alone lie in a box of one pixel.
              for (let up = el; up && up !== row.parentElement; up = up.parentElement) if (up.getBoundingClientRect().width <= 1 && getComputedStyle(up).display !== "contents") return false
              return r.width > 1
            })
            const under = boxes.filter(([, r]) => r.right > svg.left + .5 && r.left < svg.right + 3 && r.bottom > svg.top + .5 && r.top < svg.bottom - .5)
            // The name has its room, and no size, mark or count lies on another.
            const first = boxes.filter(([el]) => el.matches("[data-tokens], [data-guarded], [data-unread], .o-row-active *, .o-row-count button") || el.closest("[data-name]"))
            const crossed = first.filter(([a, r]) => first.some(([b, s]) => a !== b && !a.contains(b) && !b.contains(a) && r.right > s.left + .5 && r.left < s.right - .5 && r.bottom > s.top + 1 && r.top < s.bottom - 1))
            return {
              name: name?.textContent.trim().split("\n")[0].slice(0, 24), size: [svg.width, svg.height], x: svg.left, end,
              whole: Number.isInteger(svg.left), below: !box || svg.top >= box.top,
              level: row.querySelector("[data-skyline]").dataset.skyline, under: under.map(([el]) => el.textContent.trim().slice(0, 12) || el.className).join(),
              crossed: crossed.map(([el]) => el.textContent.trim().slice(0, 12)).join(), wide: name.getBoundingClientRect().width,
              label: row.querySelector("[data-skyline]").getAttribute("aria-label"), at: [svg.left, svg.top]
            }
          }), list)
        const rows = await measure()
        const rail = phone ? 0 : await tab.evaluate(() => Math.round(document.querySelector("#rail").getBoundingClientRect().right))
        await tab.screenshot({path: proof + "/skyline-" + at + ".png", ...(phone ? {} : {clip: {x: 0, y: 0, width: rail, height: 1500}})})
        if (rows.length < 13) misses.push(at + " draws " + rows.length + " of 13 rows")
        // The buttons under the pointer stand left of the picture.
        if (!phone) for (const name of ["Tide table", "Harbor rebuild", "Ferry timetable"]) {
          const row = tab.locator(list + " .o-triage-row", {hasText: name}).first()
          await row.hover()
          const [quick, svg] = await Promise.all([row.locator(".o-row-quick").boundingBox(), row.locator("[data-skyline] svg").boundingBox()])
          if (!quick || quick.x + quick.width > svg.x) misses.push(at + " " + name + " has its buttons on the picture")
          if (look === "dark" && name === "Harbor rebuild") await tab.screenshot({path: proof + "/skyline-hover-" + at + ".png", clip: {x: 0, y: 0, width: rail, height: 1500}})
        }
        // The same with the longest numbers a row can have.
        await tab.evaluate(list => {
          for (const el of document.querySelectorAll(list + " [data-tokens]")) el.firstChild.data = "888.8M"
          for (const el of document.querySelectorAll(list + " .o-row-count button, " + list + " a[data-thread-row] > [data-tone=turn]")) el.textContent = "128"
        }, list)
        const long = await measure()
        for (const [n, row] of long.entries()) if (row.x !== rows[n].x) misses.push(at + " " + row.name + " moves for a long number")
        for (const row of [...rows, ...long]) {
          if (String(row.size) !== "39,13") misses.push(at + " " + row.name + " is " + row.size)
          if (!row.whole) misses.push(at + " " + row.name + " stands at " + row.at)
          if (row.under) misses.push(at + " " + row.name + " lies on " + row.under)
          if (row.crossed) misses.push(at + " " + row.name + " has things that cross: " + row.crossed)
          if (row.wide < 48) misses.push(at + " " + row.name + " has " + row.wide + " px for its name")
        }
        const columns = [...new Set(rows.map(row => row.x))]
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
