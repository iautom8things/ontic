// Jump to a turn names the last turn once and stays open while they look for one.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height, colorScheme] of [[1512, 945, "light"], [1512, 945, "dark"], [390, 844, "light"], [390, 844, "dark"]]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, colorScheme, hasTouch: phone, storageState: await page.context().storageState()
    })
    // WebKit calls a size that is told one frame later an error.
    tab.on("pageerror", error => error.message.startsWith("ResizeObserver loop") || misses.push(width + " page error: " + error.message.slice(0, 200)))
    const shot = name => tab.screenshot({path: proof + "/wave26-" + name + "-" + width + "-" + colorScheme + ".png"})
    const step = async (name, run) => {
      try {
        await run((ok, data) => { if (!ok) throw Error(JSON.stringify(data)) })
      } catch (error) {
        misses.push([width, colorScheme, name].join(" ") + ": " + error.message.slice(0, 400))
      }
      await shot(name.replaceAll(" ", "-"))
    }
    const index = tab.locator("#turn-index"), rows = index.locator("#turn-index-rows button")
    const open = async () => {
      if (await index.isVisible()) return
      await tab.locator("#thread-more-toggle").click()
      await tab.locator("#turn-index-toggle").click()
      await rows.first().waitFor()
      await tab.waitForTimeout(600)
    }
    const look = () => tab.evaluate(() => {
      const list = document.querySelector("#turn-index-rows"), sheet = document.querySelector("#turn-index")
      const box = list.getBoundingClientRect()
      return {
        open: sheet.dataset.state === "open", scroll: Math.round(list.scrollTop),
        current: list.querySelector("[aria-current]")?.innerText || null,
        focus: document.activeElement?.closest("#turn-index-rows button")?.innerText || null,
        top: sheet.getBoundingClientRect().top,
        rows: [...list.querySelectorAll("button")].map(b => b.innerText.replace(/\s+/g, " ").trim()),
        seen: [...list.querySelectorAll("li:not(.sticky) button")].filter(b => {
          const r = b.getBoundingClientRect()
          return r.bottom > box.top && r.top < box.bottom
        }).map(b => b.innerText.replace(/\s+/g, " ").trim())
      }
    })
    // The prompt with these words stands in the open part of the page.
    const shows = async (check, words) => {
      await tab.waitForTimeout(1200)
      const now = await tab.evaluate(words => {
        const mine = [...document.querySelectorAll("#entries [data-entry=you] [data-bubble]")].find(b => b.innerText.includes(words))
        const r = mine?.getBoundingClientRect(), sheet = document.querySelector("#turn-index").getBoundingClientRect()
        return {
          top: r?.top, bottom: r?.bottom, covered: innerWidth >= 1280 && r?.right > sheet.left, header: document.querySelector("#thread-top").getBoundingClientRect().bottom,
          under: innerWidth < 761 && sheet.height ? sheet.top : document.querySelector("#composer-dock").getBoundingClientRect().top
        }
      }, words)
      check(!now.covered && now.top >= now.header - 1 && now.top < now.under - 20, {words, ...now})
    }
    const pick = async (check, n) => {
      const row = index.locator("#turn-index-rows li:not(.sticky) button:not([data-i=earlier])").nth(n)
      await row.scrollIntoViewIfNeeded()
      const words = (await row.locator("[data-slot=text]").innerText()).trim(), before = await look()
      await row.click()
      await shows(check, words)
      const now = await look()
      check(now.open && now.scroll === before.scroll && now.focus?.includes(words) && now.current?.includes(words), {before, now})
    }
    try {
      await tab.goto(new URL("/chat/garden-plan", page.url()).href)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true] > *", {state: "attached"})
      await tab.waitForTimeout(1200)
      await step("one last turn", async check => {
        await open()
        const {rows} = await look()
        check(rows[0].startsWith("Last turn ") && rows.filter(r => r.startsWith("Last turn")).length === 1, rows)
        const last = (await tab.locator("#entries [data-entry=you] [data-bubble]").last().innerText()).replace(/\s+/g, " ").trim()
        check(rows.filter(r => r.includes(last)).length === 1 && rows[0].includes(last), {last, rows})
      })
      await step("two picks in a row", async check => {
        await open()
        await pick(check, 1)
        await pick(check, 3)
      })
      await step("last turn from there", async check => {
        await open()
        const words = (await rows.first().locator("[data-slot=text]").innerText()).replace("Last turn", "").trim()
        await rows.first().click()
        await shows(check, words)
        const now = await look()
        check(now.open && now.current?.includes(words), now)
      })
      await step("earlier messages", async check => {
        await open()
        const earlier = index.locator("[data-i=earlier]")
        if (!await earlier.count()) return
        const before = await look()
        await earlier.click()
        await tab.waitForFunction(n => document.querySelectorAll("#turn-index-rows button").length > n, before.rows.length, {timeout: 8000})
        await tab.waitForTimeout(600)
        const now = await look()
        check(now.open && now.focus && before.seen.filter(r => r !== "Earlier messages").slice(0, 1).every(r => now.seen.includes(r)), {before, now})
      })
      await step("escape closes", async check => {
        await open()
        await tab.keyboard.press("Escape")
        await index.waitFor({state: "hidden", timeout: 3000})
        check(!(await look()).open, "open")
      })
      if (!phone) await step("a press outside lands", async check => {
        await open()
        const copy = await tab.evaluateHandle(() => [...document.querySelectorAll("#entries button")].filter(b => {
          const r = b.getBoundingClientRect()
          return b.checkVisibility() && r.top > 100 && r.bottom < innerHeight - 200
        }).pop())
        await copy.evaluate(b => { b.addEventListener("click", () => { window.landed = true }, {once: true}) })
        const {x, y, width, height} = await copy.boundingBox()
        await tab.mouse.move(x + width / 2, y + height / 2)
        await tab.mouse.down()
        await tab.waitForTimeout(150)
        await tab.mouse.up()
        await tab.waitForTimeout(300)
        const now = await tab.evaluate(() => ({landed: window.landed, room: "turnIndex" in document.documentElement.dataset}))
        check(now.landed && !now.room, now)
        await tab.keyboard.press("Escape")
      })
      await step("a tap outside closes", async check => {
        await open()
        await tab.mouse.click(phone ? 200 : 600, 90)
        await index.waitFor({state: "hidden", timeout: 3000})
        check(!(await look()).open, "open")
      })
    } catch (error) {
      misses.push(width + " " + colorScheme + ": " + error.message.slice(0, 400))
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
