// A link to a card opens the thread at the card's own place, with what led to it above.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], webkit = process.env.ONTIC_BROWSER === "webkit"
  for (const [width, height, first] of [[1440, 900, 1810], [390, 844, 1820]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState()
    })
    // WebKit calls a size that is told one frame later an error.
    tab.on("pageerror", error => error.message.startsWith("ResizeObserver loop") || misses.push(width + " page error: " + error.message.slice(0, 200)))
    const chat = "/chat/release-notes-" + width
    const step = async (name, run) => {
      try {
        await run((ok, data) => { if (!ok) throw Error(JSON.stringify(data)) })
      } catch (error) {
        misses.push(width + " " + name + ": " + error.message.slice(0, 400))
      }
    }
    const shot = async name => {
      // The folder in the header is this run's own.
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/wave18-" + name + "-" + width + ".png"})
    }
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true] > *", {state: "attached"})
      await tab.waitForTimeout(1500)
      // What waits opens in the workbench. Its place in the thread is what this looks at.
      if (await tab.locator("#thread-workbench[data-state=open]").count()) {
        await tab.locator("#workbench-close").click()
        await tab.waitForTimeout(700)
      }
      await tab.mouse.move(width / 2, 420)
    }
    // Where the card is, what stands above and below it, and how far the page is scrolled.
    const look = id => tab.evaluate(id => {
      const s = document.querySelector("#main"), el = document.getElementById(id)
      const r = el?.getBoundingClientRect()
      const words = side => [...document.querySelectorAll("#entries [data-entry=you], #entries article")]
        .filter(row => el && !el.contains(row) && el.compareDocumentPosition(row) & side)
        .map(row => row.innerText.match(/(?:release|Release|Row) (\d+)/)?.[1]).filter(Boolean).map(Number)
      const earlier = document.querySelector("#show-earlier")
      return {
        top: r && Math.round(r.top), bottom: r && Math.round(r.bottom),
        edge: Math.round(document.querySelector("#thread-top").getBoundingClientRect().bottom),
        dock: Math.round(document.querySelector("#composer-dock").getBoundingClientRect().top),
        above: words(Node.DOCUMENT_POSITION_PRECEDING).pop() ?? null,
        below: words(Node.DOCUMENT_POSITION_FOLLOWING)[0] ?? null,
        first: words(Node.DOCUMENT_POSITION_PRECEDING)[0] ?? null,
        scrolled: Math.round(s.scrollTop),
        earlierBelow: !!(earlier && el && el.compareDocumentPosition(earlier) & Node.DOCUMENT_POSITION_FOLLOWING),
        pill: document.querySelector("#thread-return")?.innerText.trim(),
        wide: s.scrollWidth > s.clientWidth
      }
    }, id)
    const inView = (check, now) =>
      check(now.top >= now.edge && now.bottom <= now.dock && !now.wide && !now.earlierBelow, now)
    // Wheel up from the card: the page moves, and older messages come.
    const scrollsUp = async (check, id) => {
      const before = await look(id)
      // In WebKit older messages that come in end the wheel's scroll, so it may take some more.
      let moved = before
      for (let n = 0; n < (webkit ? 6 : 1) && moved.top <= before.top + 100; n++) {
        await tab.mouse.wheel(0, -300)
        await tab.waitForTimeout(500)
        moved = await look(id)
      }
      check(moved.top > before.top + 100, {before, moved})
      for (let n = 0; n < 12; n++) { await tab.mouse.wheel(0, -1500); await tab.waitForTimeout(250) }
      const after = await look(id)
      check(before.first === 1 || after.first < before.first, {before, after})
    }
    try {
      await open(chat)
      const unread = (await look("entries")).pill
      for (const [k, kind, above, below, name] of [
        [1, "hold", 36, 36, "newest-page"], [2, "hold", 12, 12, "older-page"], [3, "hold", 20, 20, "settled"]
      ]) {
        const ref = "h-" + (first + k), id = "entry-" + kind + "-" + ref
        await step(name, async check => {
          await open(chat + "?item=" + ref)
          await shot(name)
          const now = await look(id)
          inView(check, now)
          check(now.above === above && now.below === below, now)
          check(await tab.locator("#pinned-item").count() === 0, "pinned too")
          await scrollsUp(check, id)
          await shot(name + "-scrolled-up")
        })
      }
      await step("no place, waiting", async check => {
        const id = "entry-hold-h-" + (first + 4)
        await open(chat + "?item=h-" + (first + 4))
        await shot("no-place")
        const now = await look(id)
        inView(check, now)
        check(now.above === 40 && now.below === null, now)
        await scrollsUp(check, id)
      })
      for (const [ref, name] of [["h-" + (first + 5), "no-place-settled"], ["h-99999", "no-match"]]) {
        await step(name, async check => {
          await open(chat + "?item=" + ref)
          await shot(name)
          const now = await look("pinned-item")
          inView(check, now)
          check(now.above === 40 && now.below === null, now)
          await scrollsUp(check, "pinned-item")
        })
      }
      await step("the jumps spend no unread place", async check => {
        await tab.goto(new URL("/", page.url()).href)
        await open(chat)
        const now = await look("entries")
        // A card above got its answer meanwhile and is a line shorter, so one more can be in view.
        check(parseInt(now.pill) >= parseInt(unread) - 1, {unread, now: now.pill})
      })
      await step("a tap in the open thread", async check => {
        await tab.evaluate(href => liveSocket.execJS(document.getElementById("thread"),
          JSON.stringify([["patch", {href, replace: false}]])), chat + "?item=h-" + (first + 2))
        await tab.waitForTimeout(2500)
        const now = await look("entry-hold-h-" + (first + 2))
        inView(check, now)
        check(now.above === 12 && now.below === 12, now)
      })
      await step("linked", async check => {
        const id = "object-peer-sparebox--hold-h-8"
        await open("/instances/sparebox/chat/triage-pm?item=h-8")
        await shot("linked")
        const now = await look(id)
        inView(check, now)
        check(now.above === 20 && now.below === null, now)
        await scrollsUp(check, id)
      })
    } catch (error) {
      misses.push(width + " " + error.message.split("\n")[0])
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
