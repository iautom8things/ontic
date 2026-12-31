// Home keeps the owner's place while they clear Waiting on you, and a thread while they read up.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const width of [1440, 390]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height: 844},
      storageState: await page.context().storageState()
    })
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    // A slow reply lets them reach the top before older messages land.
    await tab.addInitScript(() => sessionStorage.setItem("phx:live-socket:latency-sim", "300"))
    const step = async (name, run) => {
      try {
        await run((ok, data) => { if (!ok) throw Error(JSON.stringify(data)) })
      } catch (error) {
        misses.push(width + " " + name + ": " + error.message.slice(0, 400))
      }
      await tab.screenshot({path: proof + "/wave14-" + name.replaceAll(" ", "-") + "-" + width + ".png"})
    }
    const frames = () => tab.evaluate(() => new Promise(done =>
      requestAnimationFrame(() => requestAnimationFrame(done))))
    const wheel = async dy => { await tab.mouse.wheel(0, dy); await frames() }
    const near = (a, b) => Math.abs(a - b) <= 2
    // Where a row or an entry sits under the header. The page moves up by
    // what the dock grows (the ask pill), so that counts as no move.
    const at = id => tab.evaluate(id => {
      const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
      const dock = document.querySelector("#composer-dock")?.offsetHeight || 0
      return Math.round(document.getElementById(id).getBoundingClientRect().top - edge + dock)
    }, id)
    const look = () => tab.evaluate(() => ({
      top: Math.round(document.querySelector("#main").scrollTop),
      home: document.querySelector("#home")?.offsetHeight,
      entries: document.querySelectorAll("#entries > *").length
    }))
    // The id of the first row, or entry, that starts below the header.
    const first = selector => tab.evaluate(selector => {
      const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
      return [...document.querySelectorAll(selector)].find(el => el.getBoundingClientRect().top >= edge).id
    }, selector)
    const scrollTo = (id, y) => tab.evaluate(([id, y]) => {
      const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
      const main = document.querySelector("#main")
      main.dispatchEvent(new WheelEvent("wheel", {deltaY: -1}))
      main.scrollTop += document.getElementById(id).getBoundingClientRect().top - edge - y
    }, [id, y])
    const end = async () => {
      await wheel(200000)
      await tab.waitForFunction(() => {
        const s = document.querySelector("#main")
        return s.scrollHeight - s.clientHeight - s.scrollTop < 2
      })
    }
    const gap = () => tab.locator("#main").evaluate(s => Math.round(s.scrollHeight - s.clientHeight - s.scrollTop))
    // Focus elsewhere, so settling a row moves none. With none at all it goes to the next card.
    const away = () => tab.locator("#toolbar-home:visible, #page-search:visible").first()
      .evaluate(el => el.focus({preventScroll: true}))
    const climb = async () => {
      for (let last = -1, now = await look(); now.top !== last; last = now.top, now = await look()) await wheel(-600)
    }
    // A Playwright click would scroll to the button first.
    const press = async (row, action) => {
      await tab.evaluate(([row, action]) =>
        document.querySelector("#" + row + " [id$='" + action + "']").click(), [row, action])
      await tab.waitForSelector("#" + row, {state: "detached", timeout: 15000})
      await tab.waitForTimeout(400)
    }
    const rows = action => tab.evaluate(action =>
      [...document.querySelectorAll("#waiting-index > li [id$='" + action + "']")].map(el => el.closest("li").id), action)
    const row = async action => (await rows(action))[0]
    const middle = async () => { const all = await rows("-thumbs"); return all[all.length >> 1] }
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      const ready = path === "/" ? ["#waiting-index > li"] : ["#entries[data-thread-ready=true] > *", "#show-earlier"]
      for (const one of ready) await tab.waitForSelector(".phx-connected " + one, {state: "attached"})
      await tab.waitForTimeout(1200)
      await tab.mouse.move(width / 2, 420)
    }
    try {
      await open("/")
      await step("scroll down Home and up", async check => {
        const before = await look()
        await end()
        await climb()
        await tab.waitForTimeout(1500)
        const after = await look()
        check(after.top === 0 && after.entries === 0 && after.home === before.home, {before, after})
      })

      for (const times of [3, 4]) {
        await open("/")
        await step("settle " + times + " at the top", async check => {
          let grew = 0
          for (let n = 0; n < times; n++) {
            const before = await look()
            await away()
            await press(await row("-thumbs"), "-thumbs")
            const after = await look()
            grew = Math.max(grew, after.home - before.home)
            check(after.top === 0, {before, after})
          }
          // The rows below the first ones are short on the desk, so a tall note comes only now.
          if (times === 4) check(grew > 100, "no tall note took a free place")
        })
      }

      await open("/")
      await step("settle at the end of the page", async check => {
        await end()
        await away()
        const before = await gap()
        await press(await row("-settle"), "-settle")
        const after = await gap()
        check(before <= 2 && after <= 2, {before, after})
      })

      await open("/")
      await step("settle above the reader", async check => {
        // Not the row right above them: that row would take over its group label and grow.
        const gone = await row("-thumbs")
        // Far down, so that the page still has room to scroll once a row above is gone.
        await scrollTo((await rows("-thumbs")).at(-1), 60)
        await tab.waitForTimeout(100)
        const reading = await first("#waiting-index > li")
        const before = await at(reading)
        await away()
        await press(gone, "-thumbs")
        const after = await at(reading)
        check(near(before, after), {reading, before, after})
      })

      await open("/")
      await step("click a row in the middle", async check => {
        const gone = await middle()
        await scrollTo(gone, 300)
        await tab.waitForTimeout(100)
        const reading = await first("#waiting-index > li")
        const before = await at(reading)
        await tab.locator("#" + gone + "-thumbs").click()
        await tab.waitForSelector("#" + gone, {state: "detached", timeout: 15000})
        await tab.waitForTimeout(400)
        const after = await at(reading)
        check(near(before, after), {reading, before, after})
      })

      await open("/")
      await step("settle a tall note from its end", async check => {
        const tall = await tab.evaluate(() => {
          const li = document.querySelector("#waiting-index > li [id$='-settle']").closest("li")
          return {id: li.id, high: li.offsetHeight, next: li.nextElementSibling.id}
        })
        const under = () => tab.evaluate(id => Math.round(document.getElementById(id).getBoundingClientRect().top -
          document.querySelector("#thread-top").getBoundingClientRect().bottom), tall.next)
        await scrollTo(tall.id, 200 - tall.high)
        await tab.waitForTimeout(100)
        await press(tall.id, "-settle")
        const after = await under()
        check(tall.high > 200 && Math.abs(after) <= 60, {tall, after})
      })

      await open("/")
      await step("settle the last row of the page", async check => {
        const last = () => tab.evaluate(() => {
          const rows = document.querySelectorAll("#waiting-index > li")
          const li = rows[rows.length - 1]
          const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
          return {id: li.id, rows: rows.length, high: li.offsetHeight, at: Math.round(li.getBoundingClientRect().top - edge)}
        })
        const before = await last()
        await scrollTo(before.id, 200 - before.high)
        await tab.waitForTimeout(100)
        await press(before.id, "-settle")
        const after = await last()
        check(before.high > 200 && after.rows === 25 && after.id !== before.id && Math.abs(after.at) <= 60, {before, after})
      })

      // Home and the chief's thread patch into each other on one socket and one hook.
      await open("/")
      await step("go to the chief's thread and back", async check => {
        const go = async path => {
          await tab.evaluate(path => window.liveSocket.js().patch(path), path)
          await tab.waitForFunction(path => location.pathname === path &&
            !!document.querySelector("#home") === (path === "/") &&
            document.querySelector(path === "/" ? "#waiting-index > li" : "#entries[data-thread-ready=true] > *"), path)
          await tab.waitForTimeout(2500)
        }
        // A slow machine draws the ask pill long after the place is restored.
        // Only Chromium can play one.
        const cdp = process.env.ONTIC_BROWSER === "webkit" ? null : await tab.context().newCDPSession(tab)
        await cdp?.send("Emulation.setCPUThrottlingRate", {rate: 12})
        await tab.evaluate(() => { document.querySelector("#thread-body").probe = true })
        await scrollTo(await middle(), 100)
        await tab.waitForTimeout(100)
        await go("/chat/chief-of-staff")
        const opened = await gap()
        check(opened <= 2, {opened})
        await wheel(-700)
        await tab.waitForTimeout(100)
        // WebKit ends a wheel's scroll when the ask pill comes, close to the card that sends it away.
        while (await gap() < 690) {
          await wheel(-300)
          await tab.waitForTimeout(400)
        }
        // Its last wheel can still move the page, and a place counts only once that is over.
        for (let last = NaN, now = await gap(); now !== last; last = now, now = await gap()) await tab.waitForTimeout(400)
        const reading = await first("#entries > [id^=entry-]:not([id^=entry-day-])")
        const before = await at(reading)
        await go("/")
        const home = await look()
        check(home.top === 0, {home})
        await go("/chat/chief-of-staff")
        const after = await at(reading)
        check(near(before, after), {reading, before, after})
        check(await tab.evaluate(() => document.querySelector("#thread-body").probe), "the page reloaded")
        await cdp?.send("Emulation.setCPUThrottlingRate", {rate: 1})
      })

      await step("a patch with no container", async () => {
        await tab.evaluate(() => {
          window.liveSocket.domCallbacks.onPatchStart(undefined)
          window.dispatchEvent(new CustomEvent("ontic:patch"))
        })
      })

      // The keyboard reaches the button with no scroll by hand. The page stays there.
      await open("/chat/chief-of-staff")
      await step("reach Show earlier by keyboard", async check => {
        const {entries} = await look()
        await tab.locator("#show-earlier").focus()
        await tab.waitForTimeout(400)
        const reading = await first("#entries > [id^=entry-]:not([id^=entry-day-])")
        const before = await at(reading)
        check(await gap() > 1000, "the page went back to its end")
        await tab.keyboard.press("Enter")
        await tab.waitForFunction(n => document.querySelectorAll("#entries > *").length > n, entries, {timeout: 8000})
        await tab.waitForTimeout(400)
        const after = await at(reading)
        check(near(before, after), {reading, before, after})
      })

      // A thread has nothing above its messages, so scrolling up still loads more.
      await open("/chat/chief-of-staff")
      await step("scroll up in a thread", async check => {
        const {entries} = await look()
        await tab.locator("#show-earlier").evaluate(el => {
          const main = document.querySelector("#main")
          main.dispatchEvent(new WheelEvent("wheel", {deltaY: -9000}))
          main.scrollTop += el.getBoundingClientRect().top - 60
        })
        await tab.waitForTimeout(60)
        const reading = await first("#entries > [id^=entry-]:not([id^=entry-day-])")
        const before = await at(reading)
        await tab.waitForFunction(n => document.querySelectorAll("#entries > *").length > n, entries, {timeout: 8000})
        await tab.waitForTimeout(400)
        const after = await at(reading)
        check(near(before, after), {reading, before, after})
      })
    } catch (error) {
      misses.push(width + " " + error.message.split("\n")[0])
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.length + " missed\n" + misses.join("\n"))
}
