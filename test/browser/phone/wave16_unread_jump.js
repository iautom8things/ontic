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
      const box = el => { const r = el?.getBoundingClientRect(); return r && {top: Math.round(r.top), bottom: Math.round(r.bottom), left: Math.round(r.left), right: Math.round(r.right)} }
      const s = document.querySelector("#main")
      const pill = document.querySelector("#thread-return"), sent = document.querySelector("#last-sent")
      const mine = [...document.querySelectorAll("#entries [data-entry=you]")].pop()
      return {
        gap: Math.round(s.scrollHeight - s.clientHeight - s.scrollTop),
        edge: Math.round(document.querySelector("#thread-top").getBoundingClientRect().bottom),
        dock: Math.round(document.querySelector("#composer-dock").getBoundingClientRect().top),
        wide: document.documentElement.scrollWidth > innerWidth || s.scrollWidth > s.clientWidth,
        words: pill.inert ? null : pill.innerText.trim(),
        pill: box(pill),
        sent: sent.inert ? null : box(sent), sentWords: sent.innerText.trim(),
        field: Math.round(document.querySelector("#composer").getBoundingClientRect().top),
        asked: box(document.querySelector("#question-line [data-question]:not([hidden])")),
        later: box(document.querySelector("#question-line [data-question]:not([hidden]) [data-later]")),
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
    // The count stands in the dock with Last turn, so neither lies on a message. Last turn ends
    // the row, beside the question of another agent when one waits. There the phone gives the
    // count a line of its own.
    const inDock = (check, now) => {
      const {pill, sent, later, asked} = now, tall = width === 390 ? 44 : 28
      const within = box => box.top >= now.dock && box.bottom <= now.field && box.bottom - box.top >= tall
      const apart = (a, b) => a.right <= b.left || b.right <= a.left || a.bottom <= b.top || b.bottom <= a.top
      check(!now.wide && within(pill) && (!asked || apart(pill, asked)), now)
      if (!sent) return
      check(within(sent) && apart(pill, sent), now)
      check(!later || (later.right <= sent.left && later.left > now.asked.left), now)
      check(now.sentWords === (later && width === 390 ? "" : "Last turn"), now)
    }
    const add = n => tab.evaluate(n => {
      for (let i = 0; i < n; i++) {
        const row = document.createElement("div")
        row.id = "entry-live-" + Math.random()
        row.innerHTML = '<article data-entry="agent"><p class="py-3">Batch 41 matches the schedule.</p></article>'
        document.querySelector("#entries").append(row)
      }
    }, n)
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
        inDock(check, now)
      })
      // The visit is stamped now, so the page opens with its last ten turns only.
      await step("it opens there again and again", async check => {
        // The 22nd reply, the last they had seen.
        const reading = async () => ({
          top: await tab.locator("#entries article", {hasText: "Batch 22 matches"}).first()
            .evaluate(el => Math.round(el.getBoundingClientRect().top)),
          count: parseInt((await look()).words)
        })
        const before = await reading()
        for (const time of [1, 2]) {
          await tab.goto(new URL("/", page.url()).href)
          await open("/chat/import-log-" + width)
          const now = await reading()
          // The composer can be a row taller by then, which hides or shows one message.
          check(Math.abs(now.top - before.top) <= 2 && Math.abs(now.count - before.count) <= 1, {time, before, now})
        }
      })
      // Last turn comes and goes in a row the thread keeps free, so no line moves.
      await step("the row stays", async check => {
        const with_ = await look()
        check(with_.sent && with_.later, with_)
        const hide = hidden => tab.evaluate(hidden => { document.querySelector("#last-sent").inert = hidden }, hidden)
        await hide(true)
        const without = await look()
        await hide(false)
        check(without.dock === with_.dock && without.field === with_.field && without.gap === with_.gap, {with_, without})
        await tab.locator("#question-line [data-question]:not([hidden]) [data-later]").click()
        await tab.waitForTimeout(400)
        const alone = await look()
        check(!alone.asked && alone.sent && alone.sent.right === with_.sent.right, {with_, alone})
        inDock(check, alone)
        await hide(true)
        const empty = await look()
        await hide(false)
        check(empty.dock === alone.dock && empty.gap === alone.gap, {alone, empty})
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
        inDock(check, now)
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
        inDock(check, await look())
        await wheel(20000)
        const end = await look()
        check(end.gap <= 2 && end.words === null, end)
      })
      // The question was put off with Later. What waits in this thread still reads whole.
      await step("the ask pill keeps its words beside a long count", async check => {
        await wheel(-700)
        await add(12)
        await news("12 new messages")
        await tab.evaluate(() => {
          const row = document.createElement("section")
          row.id = "asked-here"
          row.dataset.status = "pending"
          row.dataset.pill = "Allow git push"
          row.innerHTML = "<button>Allow</button>"
          document.querySelector("#entries").append(row)
        })
        await tab.locator("#ask-pill-button").waitFor()
        await tab.waitForTimeout(400)
        const now = await look()
        const ask = await tab.evaluate(() => {
          const button = document.querySelector("#ask-pill-button"), label = button.querySelector("[data-pill-text]")
          const {top, bottom, left, right} = button.getBoundingClientRect()
          return {top, bottom, left, right, shown: label.clientWidth, needs: label.scrollWidth}
        })
        inDock(check, now)
        check(!now.asked && now.sent && ask.shown > 0 && ask.shown >= ask.needs, {now, ask})
        const tall = width === 390 ? 44 : 28
        check(ask.bottom - ask.top >= tall && ask.right - ask.left >= 44, ask)
        for (const box of [now.pill, now.sent])
          check(ask.bottom <= box.top || ask.right <= box.left || box.right <= ask.left, {now, ask})
        await tab.evaluate(() => document.querySelector("#asked-here").remove())
        await tab.locator("#ask-pill-button").waitFor({state: "detached"})
        await wheel(20000)
      })
      await step("go to my last message", async check => {
        const before = await look()
        check(before.sent && !before.mine, before)
        await tab.locator("#jump-last-sent").click()
        const now = await landed(check)
        check(now.mine.text.includes("batch 4.") && now.rows > before.rows, now)
        inDock(check, now)
      })
      await step("the turn index leads with it", async check => {
        await tab.locator("#return-live").click()
        await tab.waitForTimeout(900)
        await tab.locator("#thread-more-toggle").click()
        await tab.locator("#turn-index-toggle").click()
        const first = tab.locator("#turn-index-rows button").first()
        await first.waitFor()
        check((await first.innerText()).startsWith("Last turn"), await first.innerText())
        await tab.waitForTimeout(500)
        check(await first.evaluate(el => {
          const row = el.getBoundingClientRect(), list = el.closest("ol").getBoundingClientRect()
          return document.elementFromPoint(row.left + 40, row.top + row.height / 2)?.closest("button") === el && row.top >= list.top - 1
        }), "the row scrolled away")
        await shot("index")
        await first.click()
        await landed(check)
        await tab.keyboard.press("Escape")
        await tab.locator("#turn-index").waitFor({state: "hidden"})
      })
      await step("the palette goes there too", async check => {
        await tab.locator("#return-live").click()
        await tab.waitForTimeout(900)
        await tab.keyboard.press("ControlOrMeta+k")
        await tab.locator("#palette-query").fill("last turn")
        await tab.waitForTimeout(400)
        await tab.keyboard.press("Enter")
        await landed(check)
      })

      // They read every message by now, so an older part of the thread has none that is new.
      await open("/chat/import-log-" + width + "?turn=8&session=" + process.env["ONTIC_IMPORT_LOG_" + width])
      await step("an older turn counts nothing as new", async check => {
        await tab.waitForSelector("#show-newer", {state: "attached"})
        const at = await look()
        check(at.gap > 500 && !/new/.test(at.words || "") && at.sent === null, at)
        const refused = async why => {
          const top = () => tab.locator("#main").evaluate(s => Math.round(s.scrollTop))
          const before = await top()
          await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:last-sent")))
          await tab.locator("#toast-info", {hasText: "older part of the thread"}).waitFor({timeout: 5000})
          await tab.waitForTimeout(500)
          check(await top() === before, {why, before, after: await top()})
          await tab.locator("#toast-info button").last().click()
          await tab.locator("#toast-info").waitFor({state: "detached"})
        }
        await refused("Show newer")
        // A newer page that failed leaves Retry in place of Show newer.
        await tab.evaluate(() => {
          const button = document.querySelector("#show-newer")
          button.id = "retry-newer"
          button.textContent = "Retry"
        })
        await refused("Retry")
        await open("/chat/import-log-" + width + "?turn=8&session=" + process.env["ONTIC_IMPORT_LOG_" + width])
        while (await tab.locator("#show-newer").count()) {
          const {rows} = await look()
          await tab.locator("#show-newer").evaluate(el => el.click())
          await tab.waitForFunction(n => document.querySelectorAll("#entries > *").length > n, rows, {timeout: 8000})
            .catch(() => check(false, {rows, button: "brought nothing"}))
          await tab.waitForTimeout(400)
          const now = await look()
          check(!/new/.test(now.words || ""), now)
        }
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
        inDock(check, now)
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

      // The newest 50 messages no longer reach back to the one they saw last.
      for (const [name, times, least] of [["leap", 1, 100], ["flood", 2, 200]]) {
        const path = "/instances/sparebox/chat/import-" + name + "-" + width
        await open(path)
        await step("a linked " + name + " is new", async check => {
          for (let time = 1; time <= times; time++) {
            await tab.goto(new URL("/", page.url()).href)
            await open(path)
            const now = await look()
            check(parseInt(now.words) >= least && now.mark && now.mark.top > now.edge - 1 && now.mark.top < now.dock, {time, now})
            inDock(check, now)
          }
        })
      }

      // Beside a question the phone gives the count a line of its own, and no row they read moves.
      await tab.evaluate(() => localStorage.removeItem("ontic:questions-later"))
      await open(linked)
      await step("the count makes room beside a question", async check => {
        if ((await look()).words) await tab.locator("#return-live").click()
        await tab.waitForTimeout(900)
        await wheel(-300)
        const spot = () => tab.evaluate(() => {
          const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
          const row = window.spotRow ||= [...document.querySelectorAll("#entries > *")].find(el => el.getBoundingClientRect().top > edge)
          return Math.round(row.getBoundingClientRect().top)
        })
        const before = {...await look(), spot: await spot()}
        check(before.asked && before.words === null, before)
        await add(1)
        await news("1 new message")
        await tab.waitForTimeout(400)
        const now = {...await look(), spot: await spot()}
        inDock(check, now)
        check(Math.abs(now.spot - before.spot) <= 1, {before, now})
      })

      // Last, since the page hears of a pagehide as if it went, and drops its connection.
      await step("a scroll writes its place once it pauses", async check => {
        const {during, after, leaving} = await tab.evaluate(async () => {
          const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
          const s = document.querySelector("#main"), set = Storage.prototype.setItem
          let writes = 0
          Storage.prototype.setItem = function (key, value) {
            if (key.startsWith("ontic:scroll:")) writes++
            return set.call(this, key, value)
          }
          const scroll = async () => { s.scrollTop -= 2; await new Promise(requestAnimationFrame) }
          try {
            await wait(400)
            writes = 0
            for (let i = 0; i < 30; i++) await scroll()
            const during = writes
            await wait(400)
            const after = writes
            await scroll()
            window.dispatchEvent(new Event("pagehide"))
            return {during, after, leaving: writes - after}
          } finally { Storage.prototype.setItem = set }
        })
        check(during < 5 && after >= 1 && after <= during + 1 && leaving === 1, {during, after, leaving})
      })
    } catch (error) {
      misses.push(width + " " + error.message.split("\n")[0])
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
