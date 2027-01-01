// What was finished under a row in the last day, as eight bars at the end of its second line, and
// the marks above them: each kind is one column down the list, whatever else a row shows, and
// never in the way of the name (ontic.web.shell.req.skyline).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-skyline")

  for (const look of ["dark", "light", "tokyo-night"]) {
    if (look === "tokyo-night") await act("look-tokyo-night")
    // The sidebar from its narrowest to its widest, then two phones.
    for (const [width, phone] of [[260, false], [320, false], [360, false], [400, false], [480, false], [390, true], [320, true]]) {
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
        // The top of the list, before the open tree scrolls it.
        if (look === "dark" && !phone) await tab.screenshot({path: proof + "/skyline-top-" + at + ".png", clip: {x: 0, y: 0, width: width + 56, height: 1500}})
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
            const marks = "[data-meta] *, [data-stamp], [data-word], [data-instance], [data-tone], [data-tokens], [data-guarded], [data-unread], [data-harness-slot], [data-name] > :not(.o-name-flow), .o-name-flow > *, .o-row-active span, .o-row-count button, .o-row-actions button .hero, .o-row-actions button > span"
            // The marks behind a name of three lines are cut off with its end, which draws them again.
            const cut = el => el.closest(".o-name-mark")?.closest(".o-name-marked").querySelector(".o-name-end").offsetHeight > 0
            const boxes = [...row.parentElement.querySelectorAll(marks)].filter(el => el.checkVisibility() && !cut(el)).flatMap(el => [...el.getClientRects()].map(r => [el, r])).filter(([el, r]) => {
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
        // Where each kind of mark stands, over all rows.
        const places = () => tab.evaluate(list => {
          const seen = {}, wrong = []
          const box = el => { const r = el.getBoundingClientRect(); return r.width > 1 && el.checkVisibility() ? r : null }
          const put = (kind, x, name) => (seen[kind] ||= {}, (seen[kind][Math.round(x)] ||= []).push(name))
          for (const row of document.querySelectorAll(list + " a[data-thread-row], " + list + " #nav-home")) {
            if (!row.checkVisibility() || row.hasAttribute("data-council-row")) continue
            const beside = row.parentElement.classList.contains("o-triage-row") ? row.parentElement : row
            const words = row.querySelector("[data-name]"), name = words.textContent.trim().split("\n")[0].slice(0, 20)
            const all = (root, css) => [...root.querySelectorAll(css)].map(el => [el, box(el)]).filter(([, r]) => r)
            for (const [, r] of all(row, "[data-harness-slot]")) put("harness", r.left, name)
            for (const [, r] of all(row, "[data-skyline] svg")) put("block end", r.right, name)
            if (row.hasAttribute("data-one-line")) for (const [, r] of all(row, "[data-meta]")) put("block end", r.right, name)
            const first = document.createRange(); first.selectNodeContents(words)
            const line = [...first.getClientRects()].filter(r => r.width > 1 && r.height > 1).sort((a, b) => a.height - b.height || a.top - b.top)[0]
            // The size follows the words before it.
            for (const [size, r] of all(row, "[data-meta] > [data-tokens]:last-child")) {
              let before = size.previousElementSibling
              while (before && !box(before)) before = before.previousElementSibling
              if (!before) continue
              const range = document.createRange(); range.selectNodeContents(before)
              const gap = r.left - Math.min(range.getBoundingClientRect().right, before.getBoundingClientRect().right)
              if (Math.abs(before.getBoundingClientRect().top - r.top) < 4 && gap > 1.5) wrong.push(name + " has its size " + gap + " px from its text")
            }
            const level = (kind, r) => Math.abs((r.top + r.bottom) / 2 - (line.top + line.bottom) / 2) > 1.5 && wrong.push(name + " has its " + kind + " off the line by " + ((r.top + r.bottom) / 2 - (line.top + line.bottom) / 2))
            const turns = [...all(row, ":scope > [data-tone=turn]"), ...all(beside, ":scope > .o-row-count button")]
            for (const [, r] of turns) { put("orange", r.right, name); level("orange count", r) }
            for (const [, r] of all(row, ":scope > [data-unread]")) { put("orange", r.right, name); level("dot", r) }
            for (const [, r] of all(beside, ":scope > .o-row-active .bg-live-wash")) { if (r.width <= 24) put("block end", r.right, name); level("green count", r) }
            // A pin and a clock follow the last word, or the ellipsis.
            const text = words.querySelector(".o-name-text")
            if (text) {
              const short = box(words.querySelector(".o-name-end")), marks = all(text, ".o-name-mark")
              if (short && short.height > 1) {
                const cut = box(words.querySelector(".o-name-cut"))
                if (!cut || Math.abs(cut.bottom - short.bottom) > 1.5 || Math.abs(cut.right - short.right) > 1 || short.bottom > words.getBoundingClientRect().bottom + 1) wrong.push(name + " has no marks at the end of its second line")
              }
              else {
                const range = document.createRange(), walk = document.createTreeWalker(text, NodeFilter.SHOW_TEXT)
                let last = null
                for (let node; node = walk.nextNode();) if (!node.parentElement.closest(".o-name-mark") && node.data.trim()) last = node
                range.selectNodeContents(last)
                const end = [...range.getClientRects()].at(-1), mark = marks[0][1]
                if (Math.abs(mark.top + mark.height / 2 - end.top - end.height / 2) > 3 || mark.left - end.right < 1 || mark.left - end.right > 8) wrong.push(name + " has its marks " + (mark.left - end.right) + " px from its last word")
              }
            } else if (row.querySelector("[data-pinned], [data-guarded]")) wrong.push(name + " has a mark away from its name")
          }
          for (const [kind, at] of Object.entries(seen)) if (Object.keys(at).length > 1) wrong.push(kind + " stands at " + JSON.stringify(at))
          // The machines' lines above the list.
          const lines = [...document.querySelectorAll("[data-machine]")].filter(el => el.checkVisibility()).map(el => [...el.querySelectorAll("[data-running], [data-blocked], [data-stuck]")].map(s => [["running", "blocked", "stuck"].find(k => s.hasAttribute("data-" + k)), s.getBoundingClientRect()]))
          for (const line of lines) line.forEach(([kind, r], n) => { if (n && r.left - line[n - 1][1].right < 8) wrong.push("a machine's " + kind + " count is " + (r.left - line[n - 1][1].right) + " px from the one before") })
          for (const kind of ["running", "blocked", "stuck"]) if (new Set(lines.flat().filter(([k]) => k === kind).map(([, r]) => Math.round(r.left))).size > 1) wrong.push("the machines' " + kind + " counts are no column")
          for (const kind of ["harness", "orange", "block end"]) if (!seen[kind]) wrong.push("no " + kind)
          return wrong
        }, list)
        const rows = await measure()
        for (const miss of await places()) misses.push(at + " " + miss)
        const rail = phone ? 0 : await tab.evaluate(() => Math.round(document.querySelector("#rail").getBoundingClientRect().right))
        await tab.screenshot({path: proof + "/skyline-" + at + ".png", ...(phone ? {} : {clip: {x: 0, y: 0, width: rail, height: 1500}})})
        if (rows.length < 15) misses.push(at + " draws " + rows.length + " of 15 rows")
        // Pin alone stands left of the picture. A row at rest has three buttons, and they lie over its
        // picture, which comes back when the pointer leaves. The middle of a row opens its thread.
        if (!phone) for (const name of ["Tide table", "Harbor rebuild", "Ferry timetable"]) {
          const row = tab.locator(list + " .o-triage-row", {hasText: name}).first()
          await row.hover()
          const hovered = await row.evaluate(row => {
            const [whole, quick, svg] = [row, row.querySelector(".o-row-quick"), row.querySelector("[data-skyline] svg")].map(e => e.getBoundingClientRect())
            const hit = document.elementFromPoint((whole.left + whole.right) / 2, (whole.top + whole.bottom) / 2)
            return {
              three: row.querySelector(".o-row-quick").dataset.offers.includes("snooze"),
              over: quick.right > svg.left,
              drawn: getComputedStyle(row.querySelector("[data-skyline] svg")).visibility === "visible",
              opens: row.querySelector(":scope > a").contains(hit)
            }
          })
          if (hovered.three !== (name === "Tide table")) misses.push(at + " " + name + " has other buttons than expected")
          if (hovered.over && hovered.drawn) misses.push(at + " " + name + " has its buttons on the picture")
          if (!hovered.three && !hovered.drawn) misses.push(at + " " + name + " loses its picture under the pointer")
          if (!hovered.opens) misses.push(at + " the middle of " + name + " does not open it")
          if (hovered.three) {
            await tab.mouse.move(rail + 200, 700)
            if (!(await row.locator("[data-skyline] svg").isVisible())) misses.push(at + " " + name + " does not get its picture back")
          }
          if (look === "dark" && name === "Harbor rebuild") await tab.screenshot({path: proof + "/skyline-hover-" + at + ".png", clip: {x: 0, y: 0, width: rail, height: 1500}})
        }
        // The same with the longest numbers a row can have.
        await tab.evaluate(list => {
          for (const el of document.querySelectorAll(list + " [data-tokens]")) el.firstChild.data = "888.8M"
          for (const el of document.querySelectorAll(list + " .o-row-count button, " + list + " a[data-thread-row] > [data-tone=turn]")) el.textContent = "128"
        }, list)
        const long = await measure()
        for (const miss of await places()) misses.push(at + " long " + miss)
        for (const [n, row] of long.entries()) if (row.x !== rows[n].x) misses.push(at + " " + row.name + " moves for a long number")
        for (const row of [...rows, ...long]) {
          if (String(row.size) !== "47,13") misses.push(at + " " + row.name + " is " + row.size)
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
      if (rows.some(row => row.size !== "47,13" || row.heights !== "13")) misses.push(at + " " + JSON.stringify(rows))
      if (new Set(rows.map(row => row.x)).size !== 1) misses.push(at + " columns " + JSON.stringify(rows))
      if (rows.map(row => row.level).sort().join() !== "1,3") misses.push(at + " levels " + JSON.stringify(rows))
      if (await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)) misses.push(at + " scrolls sideways")
    } catch (error) { misses.push(at + ": " + error.message.slice(0, 300)) }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
