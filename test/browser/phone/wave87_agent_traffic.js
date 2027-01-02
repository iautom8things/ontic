// What agents tell each other in a thread stands on one quiet rail (ontic.web.threads.req.agent_traffic):
// rows 2 px apart, chips for what was sent, full lines for what did not arrive, and 44 px for a
// finger, on a tablet too. Nothing passes the lane, and a name over the chips covers none of them.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-agent-traffic")
  // The pane of 560 px is a desk window with no room for a sidebar beside it.
  const views = [["desk", 1440, 1000, false], ["wide", 1920, 1000, false], ["pane", 856, 1000, false], ["phone", 390, 844, true], ["tablet", 1024, 768, true]]
  for (const colorScheme of ["dark", "light"]) for (const [name, width, height, touch] of views) for (const linked of [false, true]) {
    const at = [name, linked ? "linked" : "here", colorScheme].join("-")
    const want = (ok, what) => { if (!ok) misses.push(at + ": " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: touch, isMobile: touch, reducedMotion: "reduce"})
    tab.setDefaultTimeout(8000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const shot = what => tab.screenshot({path: proof + "/wave87-" + at + "-" + what + ".png"})
    const press = el => touch ? el.tap() : el.click()
    const measure = what => tab.evaluate(touch => {
      const lane = document.querySelector("#entries").getBoundingClientRect(), bad = []
      const rows = [...document.querySelectorAll("#entries > [data-row=traffic]")]
      for (const row of rows) for (const el of row.querySelectorAll("*")) {
        if (el.closest(".sr-only") || !el.checkVisibility({visibilityProperty: true, opacityProperty: true})) continue
        const box = el.getBoundingClientRect()
        if (box.width && (box.right > lane.right + 0.5 || box.left < lane.left - 0.5)) bad.push("passes the lane: " + el.outerHTML.slice(0, 90))
        if (touch && el.matches("summary, button, a") && (box.height < 43.5 || box.width < 43.5)) bad.push("is " + box.width + " by " + box.height + ": " + el.outerHTML.slice(0, 90))
      }
      if (document.documentElement.scrollWidth > innerWidth) bad.push("the page is wider than the window")
      const ask = document.querySelector("#entries .o-sent-ask"), line = ask?.closest(".o-sent-line").getBoundingClientRect()
      if (ask && ask.getBoundingClientRect().bottom > line.bottom + 0.5) bad.push("Ask Operator passes its line")
      for (const [n, row] of rows.entries()) {
        const before = rows[n - 1]
        if (!before || row.previousElementSibling !== before) continue
        const gap = row.getBoundingClientRect().top - before.getBoundingClientRect().bottom + parseFloat(getComputedStyle(row).paddingTop)
        if (Math.abs(gap - (touch ? 0 : 2)) > 0.1) bad.push("a gap of " + gap)
      }
      return {bad, rows: rows.length}
    }, touch).then(({bad, rows}) => { want(rows >= 5, "only " + rows + " rows"); want(!bad.length, what + " " + bad.slice(0, 4).join(" | ")) })
    try {
      await tab.goto(new URL((linked ? "/instances/sparebox" : "") + "/chat/spring-beds", page.url()).href)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true] .o-sent-chip")
      await tab.waitForTimeout(1200)
      await measure("closed")
      await shot("closed")
      const chips = tab.locator("#entries .o-sent-chip")
      want(await chips.count() === 4, "chips: " + await chips.count())
      want(await tab.locator("#entries [data-chips]").count() === 2, "what did not arrive does not part the chips")
      want(await tab.locator("#entries [data-outbox=held]").count() === 1 && await tab.locator("#entries [data-outbox=failed]").count() === 1, "a message that waits or failed has no line")
      want(await chips.evaluateAll(all => all.every(chip => {
        chip.scrollIntoView({block: "center"})
        const box = chip.getBoundingClientRect()
        return chip.contains(document.elementFromPoint((box.left + box.right) / 2, (box.top + box.bottom) / 2))
      })), "a chip lies over another")
      const named = await chips.first().locator(".o-agent-name").isVisible()
      want(named === (touch || linked), "the name of a mark that tells who stands " + named)
      if (!touch) for (const n of [0, 2, 3]) {
        const chip = chips.nth(n), tip = chip.locator(".o-agent-tip")
        if (!await tip.count()) continue
        const box = await chip.boundingBox()
        for (const how of ["hover", "focus"]) {
          if (how === "hover") await chip.hover()
          else { await tab.mouse.move(2, 2); await tab.keyboard.press("Tab"); await chip.focus() }
          await tab.waitForTimeout(250)
          const over = await tip.evaluate(tip => {
            const a = tip.getBoundingClientRect(), lane = document.querySelector("#entries").getBoundingClientRect()
            const covers = [...tip.closest("[data-chips]").querySelectorAll(".o-sent-chip")].some(c => { const b = c.getBoundingClientRect(); return a.bottom > b.top + 0.5 && a.top < b.bottom && a.right > b.left && a.left < b.right })
            return {seen: tip.checkVisibility({visibilityProperty: true}), covers, out: a.right > lane.right || a.left < lane.left, mid: (a.left + a.right) / 2}
          })
          want(over.seen && !over.covers && !over.out, how + " of chip " + n + ": " + JSON.stringify(over))
        }
        want(JSON.stringify(await chip.boundingBox()) === JSON.stringify(box), "the name moved chip " + n)
        if (n === 0) await shot("name")
      }
      // The jump takes no click while nobody sees it.
      const first = tab.locator("#entries > [data-row=traffic]").first(), jump = first.locator(".o-traffic-jump")
      if (!touch) {
        await tab.mouse.move(2, 2)
        await tab.evaluate(() => document.activeElement?.blur())
        want(await jump.evaluate(el => getComputedStyle(el).pointerEvents) === "none", "an unseen link takes a click")
        await first.hover()
        want(await jump.evaluate(el => getComputedStyle(el).pointerEvents) === "auto", "the link does not show")
        await shot("row")
      }
      await press(first.locator("summary"))
      // The open text pushed the chips under the composer.
      await chips.nth(1).evaluate(el => el.scrollIntoView({block: "center"}))
      await tab.waitForTimeout(400)
      await press(chips.nth(1))
      await tab.locator("#entries [data-opened]").waitFor()
      await tab.waitForTimeout(500)
      want(await jump.isVisible(), "an open message has no link")
      const open = await first.evaluate(row => { const s = row.querySelector("summary").getBoundingClientRect(), b = row.querySelector("[data-sent-body]"); return b.getBoundingClientRect().top + parseFloat(getComputedStyle(b).paddingTop) - s.bottom })
      want(open < 12, "a blank band of " + open + " px stands over the text")
      const under = await tab.evaluate(() => {
        const panel = document.querySelector("#entries [data-opened]"), chips = [...panel.closest("[data-chips]").querySelectorAll(".o-sent-chip")]
        return chips.every(chip => chip.getBoundingClientRect().bottom <= panel.getBoundingClientRect().top + 0.5)
      })
      want(under, "the open text stands beside the chips")
      const tops = await tab.locator("#entries [data-chips]").first().locator(".o-sent-chip").evaluateAll(all => all.map(el => el.getBoundingClientRect().top))
      if (!touch) want(new Set(tops).size === 1, "an open chip parts its group")
      await measure("open")
      await shot("open")
    } catch (error) {
      misses.push(at + ": " + error.message.slice(0, 1500))
      await shot("missed")
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.join("\n"))
}
