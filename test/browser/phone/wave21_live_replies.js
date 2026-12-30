// A long thread at work keeps every reply on the page while rows leave at its top. The page
// reports the rows of watched pull requests that left, and the answer takes a while.
async (page, {act}) => {
  const misses = [], tabs = []
  const shows = n => [...document.querySelectorAll("#entries article")].pop()?.innerText.includes("Row " + n + " matches its notes and needs nothing more.")
  const chat = new URL("/chat/live-replies", page.url()).href
  try {
    for (const [width, height] of [[1440, 900], [390, 844]]) {
      const tab = await page.context().browser().newPage({
        viewport: {width, height}, storageState: await page.context().storageState()
      })
      tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
      await tab.goto(chat)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await tab.evaluate(() => {
        window.locks = 0
        new MutationObserver(all => {
          for (const {target} of all) if (target.dataset.phxRefLock && target.querySelector("#entries")) window.locks++
        }).observe(document.body, {subtree: true, attributeFilter: ["data-phx-ref-lock"]})
      })
      tabs.push([width, tab])
    }
    // Three rows a turn: what came in, the reply and its tool count. The page keeps 120.
    for (let n = 0; n < 20; n++) await act("pr-reply")
    for (let n = 0; n < 25; n++) await act("live-reply")
    for (const [, tab] of tabs) await tab.evaluate(() => liveSocket.enableLatencySim(400))
    for (let n = 0; n < 25; n++) await act("pr-reply")
    // Nobody scrolled, so the end stays in view, however slow the machine draws.
    for (const [width, tab] of tabs) {
      await tab.waitForFunction(shows, 70, {timeout: 90000}).catch(() => {})
      await tab.waitForTimeout(1000)
      const gap = await tab.evaluate(() => {
        const main = document.getElementById("main")
        return main.scrollHeight - main.clientHeight - main.scrollTop
      })
      if (gap > 1) misses.push(width + ": the page left the end by " + Math.round(gap) + " px")
    }
    // And on a page that lost its connection and has it again.
    for (const [, tab] of tabs) await tab.evaluate(() => { liveSocket.disconnect(); setTimeout(() => liveSocket.connect(), 200) })
    for (const [, tab] of tabs) await tab.waitForFunction(() => liveSocket.isConnected() && document.querySelector(".phx-connected #entries[data-thread-ready=true]"))
    await tabs[0][1].waitForTimeout(3000)
    for (let n = 0; n < 50; n++) await act("pr-reply")
    for (const [width, tab] of tabs) {
      await tab.waitForFunction(shows, 120, {timeout: 90000}).catch(() => {})
      await tab.waitForTimeout(1000)
      const now = await tab.evaluate(() => {
        const rows = [...document.querySelectorAll("#entries > *")]
        const kind = row => row.querySelector("[data-entry]")?.dataset.entry
        return {
          rows: rows.length, locks: window.locks,
          replies: rows.filter(row => kind(row) === "agent" && /Row \d+ matches/.test(row.innerText)).length,
          last: rows.map(row => row.innerText.match(/Row (\d+) matches/)?.[1]).filter(Boolean).pop(),
          alone: rows.filter((row, i) => i && kind(row) === "run" && kind(rows[i - 1]) !== "agent").length
        }
      })
      console.log("  ", width, JSON.stringify(now))
      await tab.screenshot({path: "wave21-" + width + ".png"})
      if (now.rows !== 120 || now.replies !== 40 || now.last !== "120" || now.alone || now.locks) misses.push(width + ": " + JSON.stringify(now))
      await tab.evaluate(() => liveSocket.disableLatencySim())
    }
  } finally {
    for (const [, tab] of tabs) await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
