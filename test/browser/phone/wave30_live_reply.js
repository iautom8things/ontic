// A reply that is being written, read in every frame, here and in a linked thread. Nothing that
// stands flickers or is made anew, also as the reply ends and gets its Copy, the page stays at
// the end, and a long block of code that somebody opened stays open.
async (page, {act}) => {
  const misses = [], tabs = [], origin = new URL(page.url()).origin
  const storageState = await page.context().storageState()
  try {
    for (const [width, height] of [[1440, 900], [390, 844]]) for (const [at, path] of [["here", "/chat/live-code"], ["linked", "/instances/sparebox/chat/import-log-" + width]]) {
      const tab = await page.context().browser().newPage({viewport: {width, height}, storageState, reducedMotion: "no-preference"})
      tab.on("pageerror", error => misses.push([width, at, "page error", error.message.slice(0, 200)].join(" ")))
      await tab.goto(origin + path)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      tabs.push({width, at, tab})
    }
    for (let n = 0; n < 3; n++) await act("live-reply")
    // A linked thread that another check has read opens where that one stopped.
    for (const {tab} of tabs) {
      const button = tab.locator("#return-live")
      if (await button.isVisible()) await button.click()
      await tab.waitForFunction(() => { const main = document.getElementById("main"); return main.scrollHeight - main.clientHeight - main.scrollTop <= 1 })
      // No row stands under the pointer, and the icons that fade have gone.
      await tab.mouse.move(0, 0)
      await tab.waitForTimeout(500)
    }
    const watch = () => {
      const entries = document.getElementById("entries"), main = document.getElementById("main")
      const old = new Set(entries.children), since = new Map()
      const older = [...entries.querySelectorAll(":scope > [data-copy-row]:not([data-newest-copy]) .o-copy-row")]
      const saw = window.saw = {frames: 0, anew: 0, shorter: 0, faded: 0, older: 0, marks: 0, gap: 0, gone: 0, length: 0, copy: 0, early: 0}
      let row, article, height = 0
      const look = now => {
        saw.on = requestAnimationFrame(look)
        const next = [...entries.children].find(item => !old.has(item) && item.querySelector("article"))
        if (!next) { if (row) saw.gone++; return }
        const reply = next.querySelector("article"), text = reply.querySelector(".md-prose")
        saw.frames++
        if (row && (row !== next || article !== reply)) saw.anew++
        row = next; article = reply
        if (text.textContent.length < saw.length) saw.shorter++
        saw.length = text.textContent.length
        // A block that came a while ago stands at full strength.
        for (const block of text.querySelectorAll(".reply-block > *")) {
          if (!since.has(block)) since.set(block, now)
          else if (now - since.get(block) > 1000 && getComputedStyle(block).opacity !== "1") saw.faded++
        }
        const rows = [...entries.querySelectorAll(":scope > [data-copy-row]")]
        const marked = rows.filter(item => "newestCopy" in item.dataset)
        if (rows.length && (marked.length !== 1 || marked[0] !== rows.at(-1))) saw.marks++
        // On a desk the older icons wait for the pointer.
        if (innerWidth > 1000 && older.some(icon => icon.isConnected && getComputedStyle(icon).opacity !== "0")) saw.older++
        if (next.dataset.copyRow !== undefined) saw.copy++
        else if (text.innerText.includes("Shelf 4 holds")) saw.early++
        saw.gap = Math.max(saw.gap, main.scrollHeight - main.clientHeight - main.scrollTop)
      }
      saw.on = requestAnimationFrame(look)
    }
    for (const opened of [false, true]) {
      for (const {tab} of tabs) await tab.evaluate(watch)
      const runs = [act("long-code").then(() => act("linked-code"))]
      if (opened) for (const {tab, width, at} of tabs) runs.push((async () => {
        const more = tab.locator("#entries article").last().locator("[data-show-all]:visible")
        await more.waitFor({timeout: 60000})
        await more.click()
        await tab.evaluate(() => { window.block = [...document.querySelectorAll("#entries .md-code[data-all]")].at(-1) })
      })().catch(error => misses.push([width, at, "Show all", error.message.split("\n")[0]].join(" "))))
      await Promise.all(runs)
      for (const {width, at, tab} of tabs) {
        await tab.waitForFunction(() => [...document.querySelectorAll("#entries article")].at(-1)?.innerText.includes("That is all."), null, {timeout: 60000}).catch(() => {})
        await tab.waitForTimeout(1500)
        const saw = await tab.evaluate(() => {
          cancelAnimationFrame(window.saw.on)
          const main = document.getElementById("main"), reply = [...document.querySelectorAll("#entries article")].at(-1)
          return {...window.saw, on: 0, end: main.scrollHeight - main.clientHeight - main.scrollTop, all: reply.innerText.includes("That is all."),
            open: window.block ? window.block.isConnected && window.block.hasAttribute("data-all") : null}
        })
        console.log("  ", width, at, opened ? "opened" : "followed", JSON.stringify(saw))
        const wrong = ["anew", "shorter", "faded", "older", "marks", "gone"].filter(key => saw[key])
        if (!saw.all) wrong.push("the reply is not whole")
        if (saw.frames < 20) wrong.push("too few frames")
        if (!saw.early) wrong.push("its paragraphs came only at its end")
        if (!opened && saw.end > 1) wrong.push("left the end")
        if (opened && !saw.open) wrong.push("the code closed")
        if (wrong.length) misses.push([width, at, opened ? "opened" : "followed", wrong.join(", "), JSON.stringify(saw)].join(" "))
        await tab.screenshot({path: "wave30-" + width + "-" + at + ".png"})
      }
    }
  } finally {
    for (const {tab} of tabs) await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
