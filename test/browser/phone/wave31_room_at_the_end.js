// At its end a thread leaves room for the fade above the message field, so the last line reads
// whole, with a question of another thread above the field and without one. As one comes or
// goes while they read there, nothing they read moves.
async (page, {act}) => {
  const misses = [], tabs = [], origin = new URL(page.url()).origin
  const storageState = await page.context().storageState()
  const line = tab => tab.locator("#question-line [data-question]:not([hidden])")
  try {
    for (const [width, height] of [[1440, 900], [390, 844]]) for (const [at, path] of [["here", "/chat/room-at-the-end"], ["linked", "/instances/sparebox/chat/import-log-" + width]]) {
      const phone = width === 390
      const context = await page.context().browser().newContext({viewport: {width, height}, storageState, isMobile: phone, hasTouch: phone})
      const tab = await context.newPage()
      tab.setDefaultTimeout(15000)
      await tab.goto(origin + path)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      tabs.push({width, at, tab, context})
    }
    for (let n = 0; n < 12; n++) await act("live-reply")
    const place = () => {
      const dock = document.getElementById("composer-dock"), main = document.getElementById("main")
      const rows = [...document.querySelectorAll("#thread-body > *, #entries > *")].filter(row => row.getClientRects().length && row.id !== "entries")
      const last = Math.max(...rows.map(row => row.getBoundingClientRect().bottom)), top = dock.getBoundingClientRect().top
      return {last: Math.round(last * 10) / 10, dock: Math.round(top * 10) / 10, room: Math.round((top - last) * 10) / 10,
        fade: parseFloat(getComputedStyle(dock, "::before").height), end: Math.round(main.scrollHeight - main.clientHeight - main.scrollTop),
        asked: !!document.querySelector("#question-line [data-question]:not([hidden])")}
    }
    const must = (where, now, asked) => {
      console.log("  ", where, JSON.stringify(now))
      if (now.asked !== asked) misses.push(where + ": the question " + (asked ? "is not there" : "still stands"))
      if (now.end > 1) misses.push(where + ": not at the end, " + now.end)
      if (now.room < now.fade) misses.push(where + ": " + now.room + " px of room under a fade of " + now.fade)
    }
    for (const {tab, width, at} of tabs) {
      // The last reply can still be on its way to the page.
      if (at === "here") await tab.locator("#entries", {hasText: "Row 12 matches its notes and needs nothing more."}).waitFor({state: "attached"})
      // What waits from other checks is put away first.
      if (await line(tab).count()) await tab.locator("#question-line [data-later]:visible").click()
      await tab.evaluate(() => document.activeElement?.blur())
      // A linked thread that another check has read opens where that one stopped.
      const button = tab.locator("#return-live")
      if (await button.isVisible()) await button.click()
      await tab.waitForTimeout(800)
      // WebKit on a busy machine can stop drawing with a frame still asked for, and the thread
      // moves to its end in that frame. Asking for another one wakes it.
      await tab.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))))
      must([width, at, "with none"].join(" "), await tab.evaluate(place), false)
      await tab.screenshot({path: ["wave31", width, at, "none.png"].join("-")})
    }
    for (const [step, asked] of [["ask", true], ["answer", false]]) {
      for (const {tab} of tabs) await tab.evaluate(`(() => {
        const place = ${place}, saw = window.saw = []
        const look = () => { window.looking = requestAnimationFrame(look); const now = place(); if (JSON.stringify(now) !== JSON.stringify(saw.at(-1))) saw.push(now) }
        look()
      })()`)
      await act(step)
      for (const {tab, width, at} of tabs) {
        const where = [width, at, step].join(" ")
        await (asked ? line(tab).first().waitFor() : line(tab).first().waitFor({state: "detached"})).catch(() => {})
        await tab.waitForTimeout(1200)
        const saw = await tab.evaluate(() => { cancelAnimationFrame(window.looking); return window.saw })
        must(where, saw.at(-1), asked)
        const lasts = saw.map(now => now.last)
        console.log("    ", where, "places of the last line", [...new Set(lasts)].join(" "), "dock", [...new Set(saw.map(now => now.dock))].join(" "))
        if (Math.max(...lasts) - Math.min(...lasts) > 1) misses.push(where + ": the last line went " + lasts.join(", "))
        if (saw.some(now => now.room < now.fade - 1)) misses.push(where + ": the last line lay in the fade for a moment")
        await tab.screenshot({path: ["wave31", width, at, step + ".png"].join("-")})
      }
    }
  } finally {
    for (const {context} of tabs) await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
