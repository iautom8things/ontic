// A thread opens where they stopped reading, counts what came below, and goes to their last message.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1440, 900], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState()
    })
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    const shot = name => tab.screenshot({path: proof + "/wave16-" + name + "-" + width + ".png"})
    const step = async (name, run) => {
      try {
        await run((ok, data) => { if (!ok) throw Error(JSON.stringify(data)) })
      } catch (error) {
        misses.push(width + " " + name + ": " + error.message.slice(0, 400))
      }
      await shot(name.replaceAll(" ", "-"))
    }
    const wheel = async dy => { await tab.mouse.wheel(0, dy); await tab.waitForTimeout(400) }
    const look = () => tab.evaluate(() => {
      const box = el => { const r = el?.getBoundingClientRect(); return r && {top: Math.round(r.top), bottom: Math.round(r.bottom), right: Math.round(r.right)} }
      const s = document.querySelector("#main")
      const pill = document.querySelector("#thread-return"), sent = document.querySelector("#last-sent")
      const mine = [...document.querySelectorAll("#entries [data-entry=you]")].pop()
      return {
        gap: Math.round(s.scrollHeight - s.clientHeight - s.scrollTop),
        edge: Math.round(document.querySelector("#thread-top").getBoundingClientRect().bottom),
        dock: Math.round(document.querySelector("#composer-dock").getBoundingClientRect().top),
        wide: document.documentElement.scrollWidth > innerWidth || s.scrollWidth > s.clientWidth,
        words: pill.inert ? null : pill.innerText.trim(),
        pill: box(pill), pillHigh: pill.offsetHeight,
        sent: sent.inert ? null : box(sent), sentHigh: sent.offsetHeight,
        mark: box([...document.querySelectorAll("#entry-new:not([hidden]), #entries > [data-new]")][0]),
        rows: document.querySelectorAll("#entries > *").length,
        mine: mine && {text: mine.innerText, ...box(mine.querySelector("[data-bubble]"))}
      }
    })
    const news = n => tab.waitForFunction(n => {
      const pill = document.querySelector("#thread-return")
      return !pill.inert && pill.innerText.trim() === n
    }, n, {timeout: 5000})
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true] > *", {state: "attached"})
      await tab.waitForTimeout(1200)
      await tab.mouse.move(width / 2, 420)
    }
    // The buttons float over the dock, never on it or on each other, a full tap tall.
    const floats = (check, now) => {
      check(!now.wide && now.pill.bottom <= now.dock && now.pillHigh === 44, now)
      if (now.sent) check(now.sentHigh === 44 && now.sent.bottom <= (now.words === null ? now.dock : now.pill.top), now)
    }
    const landed = async check => {
      await tab.waitForFunction(() => {
        const mine = [...document.querySelectorAll("#entries [data-entry=you] [data-bubble]")].pop()
        return mine && mine.getBoundingClientRect().top >= document.querySelector("#thread-top").getBoundingClientRect().bottom &&
          mine.getBoundingClientRect().bottom <= document.querySelector("#composer-dock").getBoundingClientRect().top
      }, null, {timeout: 15000})
      await tab.waitForTimeout(700)
      const now = await look()
      check(now.sent === null && now.mine.top >= now.edge && now.mine.bottom <= now.dock, now)
      return now
    }
    try {
      await open("/chat/import-log-" + width)
      await step("return to the last seen spot", async check => {
        const now = await look()
        check(/^\d+ new messages$/.test(now.words || ""), now)
        check(now.mark && now.mark.top > now.edge && now.mark.top < now.dock && now.gap > 500, now)
        // Their last message is not on the page yet, and the button says there is one above.
        check(!now.mine && now.sent, now)
        floats(check, now)
      })
      await step("the count falls as they read", async check => {
        const before = parseInt((await look()).words)
        await wheel(500)
        const read = parseInt((await look()).words)
        await wheel(-500)
        const back = parseInt((await look()).words)
        check(read < before && back === read, {before, read, back})
      })
      if (width === 390) await step("the keyboard is open", async check => {
        await tab.setViewportSize({width, height: 460})
        await tab.waitForTimeout(400)
        const now = await look()
        check(now.words, now)
        floats(check, now)
        await shot("keyboard")
        await tab.setViewportSize({width, height})
        await tab.waitForTimeout(400)
      })
      await step("the pill goes to the end", async check => {
        await tab.locator("#return-live").click()
        await tab.waitForTimeout(900)
        const now = await look()
        check(now.gap <= 2 && now.words === null && !now.mark, now)
      })
      await step("messages arrive while they read above", async check => {
        const add = n => tab.evaluate(n => {
          for (let i = 0; i < n; i++) {
            const row = document.createElement("div")
            row.id = "entry-live-" + Math.random()
            row.innerHTML = '<article data-entry="agent"><p class="py-3">Batch 41 matches the schedule.</p></article>'
            document.querySelector("#entries").append(row)
          }
        }, n)
        await add(1)
        await tab.waitForTimeout(700)
        const following = await look()
        check(following.gap <= 2 && following.words === null, following)
        await wheel(-700)
        await add(1)
        await news("1 new message")
        await add(2)
        await news("3 new messages")
        await tab.waitForTimeout(300)
        floats(check, await look())
        await wheel(20000)
        const end = await look()
        check(end.gap <= 2 && end.words === null, end)
      })
      await step("go to my last message", async check => {
        const before = await look()
        check(before.sent && !before.mine, before)
        await tab.locator("#jump-last-sent").click()
        const now = await landed(check)
        check(now.mine.text.includes("batch 4.") && now.rows > before.rows, now)
        floats(check, now)
      })
      await step("the turn index leads with it", async check => {
        await tab.locator("#return-live").click()
        await tab.waitForTimeout(900)
        await tab.locator("#thread-more-toggle").click()
        await tab.locator("#turn-index-toggle").click()
        const first = tab.locator("#turn-index-rows button").first()
        await first.waitFor()
        check((await first.innerText()).startsWith("My last message"), await first.innerText())
        await tab.waitForTimeout(500)
        check(await first.evaluate(el => {
          const row = el.getBoundingClientRect(), list = el.closest("ol").getBoundingClientRect()
          return document.elementFromPoint(row.left + 40, row.top + row.height / 2)?.closest("button") === el && row.top >= list.top - 1
        }), "the row scrolled away")
        await shot("index")
        await first.click()
        await landed(check)
      })
      await step("the palette goes there too", async check => {
        await tab.locator("#return-live").click()
        await tab.waitForTimeout(900)
        await tab.keyboard.press("ControlOrMeta+k")
        await tab.locator("#palette-query").fill("my last message")
        await tab.waitForTimeout(400)
        await tab.keyboard.press("Enter")
        await landed(check)
      })

      // This machine keeps no visits to a linked thread, so the browser does.
      const linked = "/instances/sparebox/chat/import-log-" + width
      await open(linked)
      await step("a linked thread opens at its end", async check => {
        const now = await look()
        check(now.gap <= 2 && now.words === null && !now.mark, now)
      })
      await tab.goto(new URL("/", page.url()).href)
      await open(linked)
      await step("a linked thread returns to the last seen spot", async check => {
        const now = await look()
        check(/^2\d new messages$/.test(now.words || ""), now)
        check(now.mark && now.mark.top > now.edge && now.mark.top < now.dock, now)
        floats(check, now)
      })
      await step("a linked thread goes to my last message", async check => {
        await tab.locator("#jump-last-sent").click()
        const now = await landed(check)
        check(now.mine.text.includes("Check the dates."), now)
      })
      await step("the linked pill goes to the end", async check => {
        await tab.locator("#return-live").click()
        await tab.waitForTimeout(900)
        const now = await look()
        check(now.gap <= 2 && now.words === null && !now.mark, now)
      })
    } catch (error) {
      misses.push(width + " " + error.message.split("\n")[0])
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
