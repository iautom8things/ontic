// The page of all terminals and the open ones in Cmd K (ontic.terminals.page_all,
// ontic.terminals.palette): the groups, the filters, an end that asks first, the empty page, and
// no row that stands outside, at two desk widths, one narrow desk and on the phone.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  for (const look of ["dark", "light"]) for (const [width, height] of [[1966, 1110], [1440, 900], [1000, 800], [390, 844]]) {
    await act("terminals-page")
    const phone = width === 390, at = width + "-" + look
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height},
      colorScheme: look, hasTouch: phone, isMobile: phone, deviceScaleFactor: phone ? 2 : 1})
    const tab = await context.newPage()
    tab.setDefaultTimeout(15000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const el = (selector, options) => tab.locator(selector, options)
    const shot = name => tab.screenshot({path: proof + "/terminals-page-" + name + "-" + at + ".png"})
    const titles = () => el("a[id^=terminal-open-]").allInnerTexts()
    const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)
    const long = "A terminal with a title that is much longer than any row has room for"
    const fits = async what => {
      const wrong = await tab.evaluate(phone => {
        const out = [], main = document.querySelector("#main")
        for (const e of [document.documentElement, main]) if (e.scrollWidth > e.clientWidth) out.push("sideways " + e.scrollWidth)
        for (const row of document.querySelectorAll(".o-term-row")) {
          const edge = row.getBoundingClientRect(), cols = [...row.querySelectorAll("[data-col]")]
          for (const e of row.querySelectorAll("*")) {
            const r = e.getBoundingClientRect()
            if (r.width && !e.closest("svg") && (r.right > edge.right + 11 || r.left < edge.left - 2)) out.push("outside " + e.tagName + " " + e.textContent.trim().slice(0, 20))
          }
          const boxes = cols.filter(c => c.dataset.col !== "who").map(c => [c.dataset.col, c.getBoundingClientRect()]).filter(([, r]) => r.width)
          for (const [n, a] of boxes) for (const [m, b] of boxes)
            if (n < m && a.left < b.right - 1 && b.left < a.right - 1 && a.top < b.bottom - 1 && b.top < a.bottom - 1) out.push(n + " lies on " + m)
        }
        if (phone) for (const e of document.querySelectorAll("#terminals-page :is(button, input, .o-term-row)")) {
          const r = e.getBoundingClientRect()
          if (r.width && (r.height < 43.5 || r.width < 43.5)) out.push("small " + Math.round(r.width) + "x" + Math.round(r.height) + " " + (e.id || e.className))
        }
        return [...new Set(out)].slice(0, 6)
      }, phone)
      want(!wrong.length, what + ": " + wrong.join(", "))
    }
    try {
      await tab.goto(new URL("/terminals", page.url()).href)
      await el("a[id^=terminal-open-]", {hasText: "Build log tail"}).waitFor()
      want(same(await titles(), ["Database migration", "Phoenix dev server", long, "Build log tail", "Scratch shell"]), "order: " + await titles())
      const summary = (await el("#terminals-summary").innerText()).replace(/\s+/g, " ")
      want(summary === "5 open across 2 machines · 1 needs you", "summary: " + summary)
      want(await el("#rail a[href='/terminals']").count() === 0, "an icon on the left")
      want(await el("[data-open]:visible").count() === (phone ? 1 : 5), "Open buttons: " + await el("[data-open]:visible").count())
      want((await el("#terminals-q").boundingBox()).width >= 250, "the filter has no room")
      await shot("list")
      await fits("list")

      await el("#terminals-q").fill("meadow")
      await el("a[id^=terminal-open-]", {hasText: "Database migration"}).waitFor({state: "detached"})
      want((await titles()).length === 3, "search: " + await titles())
      await el("#terminals-q").fill("zzz")
      await el("#terminals-none").waitFor()
      await el("#terminals-clear").click()
      await el("#terminals-machines button", {hasText: "sparebox"}).click()
      await el("a[id^=terminal-open-]", {hasText: "Scratch shell"}).waitFor({state: "detached"})
      await el("#terminals-state-ended").click()
      await el("[data-lamp=stuck]", {hasText: "Ended · Exit 1"}).waitFor()
      await shot("ended")
      await fits("ended")
      await el("#terminals-machine-all").click()
      await el("#terminals-state-open").click()

      const row = tab.locator(".o-term-row", {hasText: "Phoenix dev server"})
      await row.locator("[data-close]").click()
      await el("#terminal-keep").waitFor()
      await tab.waitForTimeout(400)
      want(await tab.evaluate(() => document.activeElement.id) === "terminal-end-sheet", "the focus is not on the question")
      await shot("end")
      const sheet = await el("#terminal-end-sheet").boundingBox()
      want(sheet.x >= 0 && sheet.x + sheet.width <= width && sheet.y + sheet.height <= height + 1, "the question stands outside")
      await el("#terminal-keep").click()
      await el("#terminal-end-sheet").waitFor({state: "detached"})
      await tab.locator(".o-term-row", {hasText: "Scratch shell"}).locator("[data-close]").click()
      await el("#terminals-toast", {hasText: "Ended Scratch shell."}).waitFor()
      await el("#terminals-toast-dismiss").click()

      // Cmd K: the place with its count, then each open one with its state.
      phone ? await el("#page-search").tap() : await tab.keyboard.press(process.platform === "darwin" ? "Meta+k" : "Control+k")
      await el("#palette-query").fill("term")
      await el("#palette-group-open-terminals", {hasText: "Build log tail"}).waitFor()
      await tab.waitForTimeout(600)
      const place = (await el("#palette-places a[href='/terminals']").innerText()).replace(/\s+/g, " ")
      want(place.includes("4 open · 1 needs you"), "the place says: " + place)
      const found = await el("#palette-group-open-terminals [data-palette-row]").evaluateAll(rows => rows.map(r => r.dataset.label))
      // Found by its title first, then what waits.
      want(same(found, [long, "Database migration", "Phoenix dev server", "Build log tail"]), "Cmd K found " + found)
      want(await el("[data-palette-row][aria-selected=true] a[href='/terminals']").count() === 1, "the place is not marked")
      await shot("palette")
      const wide = await el("#palette-content").evaluate(e => [...e.querySelectorAll("[data-palette-row]")].filter(r => r.scrollWidth > r.clientWidth + 1).length)
      want(!wide, wide + " rows of Cmd K are cut")
      await el("#palette-query").fill("phoenix")
      await el("#palette-places a[href='/terminals']").waitFor({state: "hidden"})
      await el("#palette-group-open-terminals [aria-selected=true]", {hasText: "Phoenix dev server"}).waitFor()
      await tab.keyboard.press("Enter")
      await tab.waitForURL(/\/chat\/.*terminal=/)
      await el("#workbench-terminal").waitFor()
      await el(phone ? "#workbench-sheet, .o-sheet" : "#workbench-terminal", {hasText: "Phoenix dev server"}).first().waitFor()
      await tab.waitForTimeout(500)
      await shot("opened")

      await act("terminals-page-empty")
      await tab.goto(new URL("/terminals", page.url()).href)
      await el("#terminals-empty", {hasText: "No open terminals."}).waitFor()
      await shot("empty")
      await fits("empty")
      if (phone) {
        await el("#page-bar button, #page-bar a").first().tap()
        await el("#more-terminals").waitFor()
        await tab.waitForTimeout(400)
        await shot("more")
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 2).join(" "))
      await shot("failed")
    }
    await context.close()
  }
  if (misses.length) throw Error(misses.join("; "))
}
