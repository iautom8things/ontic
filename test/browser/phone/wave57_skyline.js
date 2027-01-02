// What was finished under a row in the last day, as eight bars that come with the pointer, and what
// else stands at a row's ends: the dot of a new reply on the mark, and the counts, which take only
// the width they need (ontic.web.shell.req.skyline).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-skyline")

  // Every row's parts as boxes, and what is wrong with them.
  const read = (tab, list) => tab.evaluate(list => {
    const wrong = [], columns = {harness: new Set(), green: new Set()}, seen = {dot: 0, orange: 0, green: 0, bars: 0}
    const box = el => { const r = el?.getBoundingClientRect(); return r && r.width > 1 && el.checkVisibility() ? r : null }
    const middle = r => (r.top + r.bottom) / 2
    const cross = (a, b) => a.right > b.left + .5 && a.left < b.right - .5 && a.bottom > b.top + 1 && a.top < b.bottom - 1
    for (const row of document.querySelectorAll(list + " a[data-thread-row][data-row-grid]")) {
      if (!row.checkVisibility()) continue
      const beside = row.parentElement, words = row.querySelector("[data-name]")
      const name = words.textContent.trim().split("\n")[0].slice(0, 24)
      const range = document.createRange(), walk = document.createTreeWalker(words, NodeFilter.SHOW_TEXT), text = []
      for (let node; node = walk.nextNode();) if (node.data.trim() && box(node.parentElement)) { range.selectNodeContents(node); text.push(...range.getClientRects()) }
      const edge = words.getBoundingClientRect()
      const harness = box(row.querySelector(":scope > [data-harness-slot]"))
      const green = box(beside.querySelector(":scope > .o-row-active .bg-live-wash"))
      const orange = box(row.querySelector(":scope > [data-tone=turn]"))
      const button = box(beside.querySelector(":scope > .o-row-count button"))
      const acts = [...beside.querySelectorAll(":scope > .o-row-actions button > *")].map(box).filter(Boolean)
      columns.harness.add(Math.round(harness.left))
      if (green) { seen.green++; columns.green.add(Math.round(green.right)) }
      if (orange) seen.orange++
      for (const [kind, r] of [["green count", green], ["orange count", orange]]) if (r && Math.abs(middle(r) - middle(harness)) > 1) wrong.push(name + " has its " + kind + " off the middle by " + (middle(r) - middle(harness)))
      if (orange && button && ["left", "right", "top", "bottom"].some(side => Math.abs(orange[side] - button[side]) > 1)) wrong.push(name + " has its orange button off the count")
      if (orange && green && (orange.right > green.left - 4)) wrong.push(name + " has its counts " + (green.left - orange.right) + " px apart")
      // The name's words end where its box ends.
      const ends = [green, orange, harness, ...acts].filter(Boolean)
      for (const r of text) if (r.top < edge.bottom && r.left < edge.right && ends.some(e => cross({left: r.left, right: Math.min(r.right, edge.right), top: r.top, bottom: Math.min(r.bottom, edge.bottom)}, e))) { wrong.push(name + " has its name under what stands at its end"); break }
      if (edge.width < 48) wrong.push(name + " has " + edge.width + " px for its name")
      for (const meta of row.querySelectorAll("[data-meta] > *, [data-instance]")) { const r = box(meta); if (r && ends.some(e => cross(r, e))) wrong.push(name + " has its second line under what stands at its end") }
      const dot = row.querySelector("[data-unread]")
      if (dot) {
        seen.dot++
        const mark = dot.parentElement.querySelector("[data-mark]").getBoundingClientRect(), ink = dot.firstElementChild.getBoundingClientRect()
        if (Math.abs((ink.left + ink.right) / 2 - mark.left - 2) > 1 || Math.abs(middle(ink) - mark.top - 2) > 1) wrong.push(name + " has its dot off the corner")
        if (ink.left < row.getBoundingClientRect().left) wrong.push(name + " has its dot outside the row")
      }
      const bars = row.querySelector(":scope > [data-skyline]")
      if (bars) { seen.bars++; if (getComputedStyle(bars).opacity !== "0") wrong.push(name + " shows its bars at rest") }
    }
    for (const [kind, at] of Object.entries(columns)) if (at.size > 1) wrong.push(kind + " stands at " + [...at])
    for (const [kind, n] of Object.entries(seen)) if (!n) wrong.push("no " + kind)
    if (seen.bars < 15) wrong.push("has bars for " + seen.bars + " of 15 rows")
    return wrong
  }, list)

  // One row under the pointer: what shows, and whether anything moved.
  const look = (tab, row) => row.evaluate(row => {
    const link = row.querySelector(":scope > a"), bars = link.querySelector(":scope > [data-skyline]")
    const svg = bars?.querySelector("svg").getBoundingClientRect(), quick = row.querySelector(":scope > .o-row-quick")
    const over = bars && [...row.querySelectorAll(":scope > .o-row-quick, :scope > .o-row-active span, :scope > .o-row-count button, :scope > .o-row-actions button, :scope > a > [data-harness-slot], :scope > a [data-name]")].filter(el => {
      const r = el.getBoundingClientRect()
      return el.checkVisibility() && r.right > svg.left + .5 && r.left < svg.right - .5 && r.bottom > svg.top + .5 && r.top < svg.bottom - .5
    }).map(el => el.className || "name")
    const whole = row.getBoundingClientRect(), hit = document.elementFromPoint((whole.left + whole.right) / 2, (whole.top + whole.bottom) / 2)
    return {
      size: svg && svg.width + "," + svg.height, drawn: !!bars && getComputedStyle(bars).opacity === "1", over: over?.join(),
      three: !!quick?.dataset.offers.includes("snooze"), opens: link.contains(hit),
      places: [link, ...link.querySelectorAll("*")].map(el => { const r = el.getBoundingClientRect(); return [r.left, r.top, r.width, r.height].map(n => Math.round(n * 2) / 2).join() }).join(" ")
    }
  })

  for (const scheme of ["dark", "light", "tokyo-night"]) {
    if (scheme === "tokyo-night") await act("look-tokyo-night")
    // The sidebar from its narrowest to its widest, then two phones.
    for (const [width, place] of [[260, "rail"], [320, "rail"], [360, "rail"], [400, "rail"], [480, "rail"], [390, "phone"], [320, "phone"]]) {
      const at = place + "-" + width + "-" + scheme, phone = place === "phone", rail = place === "rail"
      const list = rail ? "#rail" : "#main"
      const context = await page.context().browser().newContext({
        storageState, viewport: phone ? {width, height: 1900} : {width: 1440, height: 1900},
        colorScheme: scheme === "light" ? "light" : "dark", hasTouch: phone, isMobile: phone
      })
      const tab = await context.newPage()
      tab.setDefaultTimeout(10000)
      tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
      const shot = (what = "") => tab.screenshot({path: proof + "/skyline-" + what + at + ".png", ...(rail ? {clip: {x: 0, y: 0, width: width + 72, height: 1900}} : {})})
      try {
        await tab.addInitScript(width => localStorage.setItem("ontic:rail-width", width), rail ? width : 320)
        await tab.goto(new URL(rail ? "/projects" : "/threads", page.url()).href)
        await tab.waitForSelector(".phx-connected " + list + " [data-skyline]", {state: "attached"})
        for (const [name, below] of [["Harbor rebuild", "Sort the mooring lines"], ["Sort the mooring lines", "Splice the stern ropes"]]) {
          const fold = tab.locator(list + " .o-triage-row", {hasText: name}).locator(".o-row-fold button").first()
          if (await fold.getAttribute("aria-expanded") === "false") await fold.click()
          await tab.locator(list + " a[data-thread-row]", {hasText: below}).first().waitFor()
        }
        await tab.mouse.move(1430, 5)
        await tab.waitForTimeout(500)
        for (const miss of await read(tab, list)) misses.push(at + " " + miss)
        await shot()
        if (await tab.locator(list + " a[data-thread-row]", {hasText: "Winter rota"}).locator("[data-skyline]").count()) misses.push(at + " draws nothing finished")
        // The bars come with the pointer and take no room. A row at rest in the sidebar has three
        // buttons there instead. The middle of a row opens its thread.
        for (const name of ["Tide table", "Harbor rebuild", "Ferry timetable", "Anchor log", "Splice the stern ropes"]) {
          const row = tab.locator(list + " .o-triage-row", {hasText: name}).first()
          if (phone) {
            await row.evaluate(row => row.querySelector(":scope > a").focus())
            if ((await look(tab, row)).drawn) misses.push(at + " " + name + " shows its bars on a touch screen")
            continue
          }
          await row.scrollIntoViewIfNeeded()
          const before = await look(tab, row)
          await row.hover({position: {x: 90, y: 8}})
          await tab.waitForTimeout(150)
          const now = await look(tab, row)
          if (now.places !== before.places) misses.push(at + " " + name + " moves under the pointer")
          if (now.size !== "47,13") misses.push(at + " " + name + " has bars of " + now.size)
          // In the narrowest sidebar Pin has the place of the bars.
          const buttons = now.three || (rail && width < 288 && name !== "Anchor log")
          if (now.drawn === buttons) misses.push(at + " " + name + (now.drawn ? " shows its bars under its buttons" : " shows no bars under the pointer"))
          if (now.drawn && now.over) misses.push(at + " " + name + " has its bars on " + now.over)
          if (rail && !now.opens) misses.push(at + " the middle of " + name + " does not open it")
          if (rail && now.three !== ["Tide table", "Splice the stern ropes"].includes(name)) misses.push(at + " " + name + " has other buttons than expected")
          if (scheme !== "tokyo-night") await shot("hover-" + name.split(" ")[0].toLowerCase() + "-")
          await tab.mouse.move(1430, 5)
        }
        if (!phone) {
          const row = tab.locator(list + " .o-triage-row", {hasText: "Harbor rebuild"}).first()
          await row.locator(":scope > a").focus()
          // On to the row's first button, which WebKit too counts as the keyboard's focus.
          await tab.keyboard.press("Tab")
          if ((await look(tab, row)).drawn === (width < 288)) misses.push(at + " has the wrong bars for the keyboard")
          await tab.evaluate(() => document.activeElement.blur())
        }
        // The same with the longest numbers a row can have.
        await tab.evaluate(list => {
          for (const el of document.querySelectorAll(list + " [data-tokens]")) el.firstChild.data = "888.8M"
          for (const el of document.querySelectorAll(list + " .o-row-count button, " + list + " a[data-thread-row] > [data-tone=turn]")) el.textContent = "128"
          for (const el of document.querySelectorAll(list + " .o-row-active .bg-live-wash")) el.lastChild.data = "99+"
          for (const el of document.querySelectorAll(list + " :is(.o-row-count, .o-row-active)")) el.dataset.digits = 3
        }, list)
        for (const miss of await read(tab, list)) misses.push(at + " long " + miss)
        if (scheme === "dark") await shot("long-")
      } catch (error) { misses.push(at + ": " + error.message.slice(0, 300)); await shot("failed-").catch(() => {}) }
      await context.close()
    }
    if (scheme === "tokyo-night") await act("look-back")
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
      await pictures.nth(1).waitFor({state: "attached"})
      await tab.waitForTimeout(500)
      const row = tab.locator("#project-threads-open .o-triage-row", {has: tab.locator("[data-skyline]")}).first()
      await row.scrollIntoViewIfNeeded()
      if (width === 1440) {
        await row.hover()
        await tab.waitForTimeout(150)
        if (!(await look(tab, row)).drawn) misses.push(at + " shows no bars under the pointer")
      }
      const rows = await pictures.evaluateAll(all => all.map(el => {
        const svg = el.querySelector("svg").getBoundingClientRect()
        const heights = [...el.querySelectorAll("rect")].slice(1).map(rect => rect.getAttribute("height"))
        return {size: svg.width + "," + svg.height, level: el.dataset.skyline, heights: heights.join()}
      }))
      await tab.screenshot({path: proof + "/skyline-" + at + ".png"})
      if (rows.some(row => row.size !== "47,13" || row.heights !== "13")) misses.push(at + " " + JSON.stringify(rows))
      if (rows.map(row => row.level).sort().join() !== "1,3") misses.push(at + " levels " + JSON.stringify(rows))
      if (await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)) misses.push(at + " scrolls sideways")
    } catch (error) { misses.push(at + ": " + error.message.slice(0, 300)) }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
