// The one Update button stands in the page's own layout, on nothing they tap: on the desk at the
// bottom right, on a row at the foot of the page or as the last row of what stands at a thread's
// right, whichever tab is open there. On the phone it is on the tab bar. There is one at a time.
async (page, {act}) => {
  await act("seed-update-button")
  await act("ask-workbench")
  await act("update-on")
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  // The part of the button that this width shows.
  const part = (tab, name) => tab.locator((tab.only || ["", "bench-", "phone-"]).map(p => "#" + p + "update-" + name).join(", ")).filter({visible: true})
  // The buttons in sight, for a script in the page.
  const bars = () => {
    window.bars = () => [...document.querySelectorAll("#update-button, #bench-update-button, #phone-update-button")]
      .filter(e => e.checkVisibility({visibilityProperty: true}))
  }
  // Every word on it reads whole.
  const whole = async (tab, name) => {
    const cut = await part(tab, "button").evaluate(b => [...b.querySelectorAll("span")]
      .filter(e => e.checkVisibility() && !e.matches(".sr-only") && (e.scrollWidth > e.clientWidth + 1 || e.scrollHeight > e.clientHeight + 2) && e.clientWidth)
      .map(e => e.textContent.trim()))
    if (cut.length) misses.push(name + " cuts " + cut.join(", "))
  }
  const paths = ["/", "/threads", "/projects", "/projects/triage", "/workers", "/prs", "/artifacts", "/schedules",
    "/tickets", "/agents", "/agents/triage-pm", "/evals", "/memory", "/sessions", "/domains", "/settings", "/instances", "/usage", "/look", "/updates"]
  const looks = [
    ["1512-light", 1512, 945, "light"], ["1512-dark", 1512, 945, "dark"],
    ["1512-folded", 1512, 945, "light", {"ontic:rail-projects-fold": "folded"}],
    ["1512-narrow", 1512, 945, "dark", {"ontic:rail-width": "260"}],
    ["1000", 1000, 800, "light"], ["1440-short", 1440, 520, "light"], ["1440-short-folded", 1440, 520, "light", {"ontic:rail-projects-fold": "folded"}],
    ["390-light", 390, 844, "light"], ["390-dark", 390, 844, "dark"]
  ]
  for (const [name, width, height, scheme, kept] of looks) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: scheme
    })
    await tab.addInitScript(kept => { for (const key in kept) localStorage.setItem(key, kept[key]) }, kept || {})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => error.message.startsWith("ResizeObserver loop") || misses.push(name + " page error: " + error.message.slice(0, 200)))
    await tab.addInitScript(bars)
    const phone = width < 761, beside = width > 1200
    const show = async what => { await act("update-" + what); await tab.waitForTimeout(500) }
    const shot = what => tab.screenshot({path: proof + "/wave21-" + what + "-" + name + ".png"})
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #shell-update", {state: "attached"})
      await tab.waitForTimeout(700)
    }
    const at = () => tab.evaluate(() => {
      const all = window.bars().map(b => {
        const r = b.getBoundingClientRect()
        return [r.left, r.top, r.width, r.height].map(Math.round).join(",")
      })
      return all.join(" and ") || "nowhere"
    })
    // At the bottom right of the window, and with `box` right under what stands there, in its width.
    const corner = async (what, box) => {
      const off = await tab.evaluate(box => {
        const r = window.bars()[0]?.getBoundingClientRect()
        if (!r) return "nowhere"
        if (innerWidth - r.right > 26 || innerHeight - r.bottom > 20) return "away from the corner"
        if (r.left < document.getElementById("rail").getBoundingClientRect().right && !document.documentElement.hasAttribute("data-bench-full")) return "over the sidebar"
        const cards = [...document.querySelectorAll(box || "#main")].filter(e => e.checkVisibility({visibilityProperty: true})).map(e => e.getBoundingClientRect())
        return cards.some(c => r.top >= c.bottom - 1 && r.top - c.bottom < 8 && r.left >= c.left && r.right <= c.right) ? "" : "not under " + (box || "the page")
      }, box)
      if (off) misses.push(name + " " + what + " has it " + off + ": " + await at())
    }
    // What the arrow opens stands over the button, whole and in the window.
    const opens = async what => {
      await part(tab, "more").click()
      await part(tab, "approves").waitFor({state: "attached"})
      await tab.waitForTimeout(400)
      const off = await tab.evaluate(() => {
        const b = window.bars()[0], s = document.getElementById(b.id.replace("button", "sheet"))
        const r = s.getBoundingClientRect(), under = b.getBoundingClientRect()
        const cut = [[r.left + 14, r.top + 4], [r.right - 14, r.top + 4], [r.left + 14, r.bottom - 4], [r.right - 14, r.bottom - 4]]
          .filter(([x, y]) => !s.contains(document.elementFromPoint(x, y)))
        return r.bottom > under.top || r.top < 0 || r.left < 0 || r.right > innerWidth || cut.length ? JSON.stringify([r, under, cut]) : ""
      })
      if (off) misses.push(name + " " + what + " opens it at " + off)
      await shot("open-" + what.replace(/\W+/g, "-"))
      await tab.keyboard.press("Escape")
      await part(tab, "sheet").waitFor({state: "hidden"})
    }
    // What the button lies on, or what cuts it.
    const clear = async what => {
      const hits = await tab.evaluate(() => {
        const [button, second] = window.bars()
        if (!button || second) return [button ? "two buttons" : "no button"]
        const b = button.getBoundingClientRect()
        const fixed = "#rail button, #rail a, #rail-projects-head, #rail-projects-list, #workbench-body, #composer, #dock-band button, #thread-inspector, #tabbar, [data-band=bottom] button, #toasts > *"
        const hits = [...document.querySelectorAll(fixed)].filter(e => {
          const r = e.getBoundingClientRect()
          if (button.contains(e) || e.closest("[inert], .o-sheet:not(.o-workbench)") || !e.checkVisibility() || !r.width || !r.height) return false
          // A row that is scrolled out of its list is not there.
          const list = e.closest("#rail-scroll, #rail-head, #rail-projects-list")?.getBoundingClientRect()
          return r.left < b.right && r.right > b.left && Math.max(r.top, list?.top ?? -1e6) < b.bottom - 0.5 &&
            Math.min(r.bottom, list?.bottom ?? 1e6) > b.top + 0.5
        }).map(e => e.id || e.tagName + " " + e.textContent.trim().slice(0, 30))
        if (b.left < 0 || b.right > innerWidth || b.top < 0 || b.bottom > innerHeight) hits.push("the screen's edge")
        for (const x of [b.left + 20, b.right - 12]) {
          if (!button.contains(document.elementFromPoint(x, b.top + b.height / 2))) hits.push("something over it")
        }
        return hits
      })
      if (hits.length) { misses.push(name + " " + what + " lies on " + hits.join(", ")); await shot("on-" + what.replace(/\W+/g, "-")) }
    }
    const places = gives => tab.evaluate(gives => JSON.stringify([...document.querySelectorAll("#main, #page-head, #composer, #dock-band, #entries > *:last-child, #tabbar, #rail-head, #rail-scroll [data-thread-row], #rail-settings, #workbench-body, #rail-projects, #rail-projects-list")].filter(e => !gives || !e.closest("#main > *"))
      .map(e => { const r = e.getBoundingClientRect(); return [e.id, Math.round(r.x), Math.round(r.y), Math.round(r.width)] }).concat(gives ? [] : [["scroll", document.querySelector("#main").scrollTop]])), gives)
    // Where it is a row of the page, a thread ends above it.
    const still = async (what, gives) => {
      await show("hide")
      const was = await places(gives)
      await show("show")
      const now = await places(gives)
      if (was !== now) misses.push(name + " " + what + " moved: " + was + " then " + now)
    }
    try {
      await open("/")
      const place = await at()
      const stays = async what => { const now = await at(); if (now !== place) misses.push(name + " " + what + " has it at " + now + ", not " + place) }
      await still("Home")
      if (!phone) { await corner("Home"); await opens("Home") }
      await shot("offer")
      await whole(tab, name)
      // A version with more digits.
      await part(tab, "all").evaluate(b => { b.querySelector("span > span").textContent = "Update to 0.2.1628" })
      await whole(tab, name)
      for (const path of paths) {
        await open(path)
        await stays(path)
        await clear(path)
        await tab.evaluate(() => document.querySelector("#main").scrollTo(0, 1e6))
        await tab.waitForTimeout(200)
        await stays("the end of " + path)
        if (!phone) continue
        // The end of a page scrolls clear of the row.
        const under = await tab.evaluate(() => {
          const b = document.getElementById("phone-update-button").getBoundingClientRect()
          return [...document.querySelectorAll("#main button, #main a, #main input, #main summary")].filter(e => {
            const r = e.getBoundingClientRect()
            return e.checkVisibility() && r.height && r.bottom > b.top + 1 && !e.closest(".o-sheet, [inert]")
          }).map(e => e.id || e.textContent.trim().slice(0, 30))
        })
        if (under.length) { misses.push(name + " the end of " + path + " hides " + under.join(", ")); await shot("end") }
      }
      await open("/chat/triage-pm")
      await tab.waitForSelector("#loading-history", {state: "detached"})
      await tab.waitForTimeout(800)
      // A thread on the phone has no tab bar, and all of it is taken.
      if (phone) {
        if (await at() !== "nowhere") misses.push(name + " a thread shows it at " + await at())
      } else await still("a thread", !beside)
      // In a thread with room beside its text it is the last row of what stands there.
      const spot = await at()
      const holds = async what => { const now = await at(); if (now !== spot) misses.push(name + " " + what + " has it at " + now + ", not " + spot) }
      const bench = async what => { await corner(what, "#thread-workbench, .o-inspector"); await clear(what) }
      const rail = async what => { await stays(what); await corner(what); await clear(what) }
      if (!phone) {
        await (beside ? bench : rail)("a thread")
        await shot("thread")
        if (beside) await opens("a thread")
        // No tab moves it.
        for (const tabName of beside ? ["artifacts", "decisions", "logs", "work"] : []) {
          await tab.locator("#panel-tabs-" + tabName).click()
          await tab.waitForTimeout(900)
          await holds("under " + tabName)
          await bench("under " + tabName)
          await shot("tab-" + tabName)
          if (tabName !== "artifacts") continue
          const wide = tab.locator(".o-inspector button[title='Full screen']:visible")
          if (!await wide.count()) { misses.push(name + " Artifacts have no full screen"); continue }
          await wide.first().click()
          await tab.waitForTimeout(700)
          await holds("Artifacts in full screen")
          await corner("Artifacts in full screen", ".o-panel-wide")
          await shot("artifacts-full")
          await tab.locator(".o-panel-wide button[title='Back beside the thread']").click()
          await tab.waitForTimeout(700)
          await holds("Artifacts after full screen")
        }
        // With two cards it is under the one at the far right, and back when that one closes.
        if (beside && height > 800) {
          await tab.locator("#workbench-cards").click()
          await tab.locator(".o-inspector:visible").waitFor()
          await tab.waitForTimeout(1200)
          await corner("two cards", ".o-inspector")
          await clear("two cards")
          await shot("two")
          await tab.locator("#inspector-close, #evidence-close").first().click()
          await tab.waitForTimeout(1500)
          await holds("one card again")
        }
        if (beside) {
          await tab.locator("#thread-more-toggle").click()
          await tab.locator("#turn-index-toggle").click()
          await tab.waitForTimeout(700)
          await holds("Jump to a turn")
          await shot("turns")
          await tab.keyboard.press("Escape")
          await tab.waitForTimeout(500)
        }
      }
      await tab.mouse.move(width / 2 + (width === 1000 ? 100 : 0), height / 2)
      for (let i = 0; i < 12; i++) {
        await tab.mouse.wheel(0, -400)
        await tab.waitForTimeout(60)
      }
      await tab.locator("#thread-return:not([inert])").waitFor()
      if (!phone) await holds("a thread scrolled up")
      await shot("thread-up")
      await tab.click("#return-live")
      if (!phone) {
        await tab.waitForTimeout(600)
        await holds("the newest message")
        // The Inspector takes the workbench's place, and the button stays.
        await tab.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
        await tab.waitForTimeout(1000)
        await holds("the Inspector")
        await (beside ? bench : rail)("the Inspector")
        await tab.locator("#inspector-close, #evidence-close").first().click()
        await tab.waitForTimeout(700)
        await holds("the Inspector closed")
        // A card keeps its buttons in sight over it, also in full screen, which covers the sidebar.
        for (const [what, path] of [["a card", "/chat/sign-shop?workbench=all"], ["a linked card", "/instances/sparebox/chat/triage-pm?item=h-8"]]) {
          await open(path)
          if (what === "a card") await tab.locator("#workbench-rows [data-item]").first().click()
          const card = tab.locator(".o-workbench-item:not([hidden])")
          await card.waitFor()
          await tab.waitForTimeout(500)
          await (beside ? bench : rail)(what)
          const low = await card.evaluate(el => {
            const box = document.getElementById("thread-workbench").getBoundingClientRect()
            const end = document.getElementById("workbench-body").getBoundingClientRect().bottom
            return [...el.querySelectorAll("[id$='-controls'] button, [data-card-foot] button")].filter(b => {
              const r = b.getBoundingClientRect()
              return r.height && (r.bottom > end + 0.5 || r.bottom > box.bottom)
            }).map(b => b.textContent.trim())
          })
          if (low.length) misses.push(name + " " + what + " hides its " + low.join(", "))
          await shot(what.replaceAll(" ", "-"))
          await tab.click("#workbench-full")
          await tab.waitForTimeout(700)
          await bench(what + " in full screen")
          await shot(what.replaceAll(" ", "-") + "-full")
          await opens(what + " in full screen")
          await tab.click("#workbench-full")
          await tab.waitForTimeout(700)
          await (beside ? bench : rail)(what + " after full screen")
        }
      }
      await open("/")
      await part(tab, "more").click()
      await part(tab, "approves").waitFor()
      await tab.waitForTimeout(400)
      await stays("what is new")
      // Right under the version stands what this build brings, and the next one reads otherwise.
      // Its first line is in view also when the list is longer than the screen.
      const first = () => part(tab, "sheet").evaluate(sheet => {
        const under = sheet.querySelector("h2").nextElementSibling
        const line = under.querySelector("li") || under
        const r = line.getBoundingClientRect()
        return r.top >= 0 && r.bottom <= innerHeight ? line.textContent.trim() : "nothing in view"
      })
      const reads = async words => { const now = await first(); if (now !== words) misses.push(name + " opens on " + now + ", not " + words) }
      await reads("Drafts keep their text over a restart")
      await shot("open")
      await show("next")
      await reads("The search finds archived threads")
      await shot("open-next")
      await show("show")
      await tab.keyboard.press("Escape")
    } catch (error) {
      misses.push(name + ": " + error.message.slice(0, 300))
      await shot("failed")
    }
    await tab.close()
  }

  // A page whose answers from Ontic wait `hold` ms, so it stays without a connection that long.
  // `updates` counts what it asks to update or to try again.
  const slow = async (width, height, path, hold) => {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "dark"
    })
    // Each place a frame has it in, from the first one on.
    await tab.addInitScript(bars)
    await tab.addInitScript(() => {
      window.spots = []
      const look = () => {
        const now = document.readyState === "loading" ? null : window.bars().map(b => { const r = b.getBoundingClientRect(); return Math.round(r.x) + "," + Math.round(r.y) }).join(" with ") || "nowhere"
        if (now && !window.spots.includes(now)) window.spots.push(now)
        requestAnimationFrame(look)
      }
      requestAnimationFrame(look)
    })
    tab.setDefaultTimeout(10000)
    tab.updates = 0
    tab.only = [width < 761 ? "phone-" : ""]
    const from = Date.now()
    await tab.routeWebSocket(/\/live\/websocket/, ws => {
      const server = ws.connectToServer()
      ws.onMessage(message => {
        if (typeof message === "string" && /"event":"(update|retry)"/.test(message)) tab.updates++
        server.send(message)
      })
      const waiting = []
      const pass = () => { while (waiting.length && Date.now() >= tab.until) ws.send(waiting.shift()) }
      server.onMessage(message => { waiting.push(message); pass() })
      const timer = setInterval(pass, 50)
      tab.on("close", () => clearInterval(timer))
    })
    tab.until = from + 60000
    await tab.goto(new URL(path, page.url()).href)
    await tab.locator("[id^=" + tab.only[0] + "update-][data-early-tap]").filter({visible: true}).waitFor()
    tab.until = Date.now() + hold
    return tab
  }
  const connected = tab => tab.waitForSelector("[data-phx-main].phx-connected", {state: "attached"})
  const word = async (tab, name, words) => {
    if (!await part(tab, "button").getByText(words, {exact: true}).isVisible()) misses.push(name + " does not say " + words)
    await whole(tab, name)
  }
  const nothing = async (tab, name) => {
    await connected(tab)
    await tab.waitForTimeout(1500)
    if (tab.updates || !await part(tab, "all").isVisible()) misses.push(name + " started the update")
    if (await tab.evaluate(() => document.documentElement.dataset.updateTap)) misses.push(name + " still says so once it is connected")
  }
  for (const [width, height, path] of [[1440, 900, "/chat/triage-pm"], [1000, 800, "/chat/triage-pm"], [1440, 900, "/"], [390, 844, "/"]]) {
    // It stands in its place before the page is connected, in each frame.
    const early = await slow(width, height, path, 3000)
    const spot = () => part(early, "button").boundingBox().then(b => [b.x, b.y].map(Math.round).join(","))
    const before = await spot()
    await early.screenshot({path: proof + "/wave21-early-" + width + (path === "/" ? "" : "-thread") + ".png"})
    if (await early.evaluate(() => document.querySelector("[data-phx-main].phx-connected"))) misses.push(width + " was connected too early")
    await connected(early)
    await early.waitForTimeout(800)
    if (await spot() !== before) misses.push(width + " moved it from " + before + " to " + await spot() + " once connected")
    const spots = await early.evaluate(() => window.spots)
    if (spots.length > 1) misses.push(width + path + " had it at " + spots.join(" and "))
    await early.close()
    if (width === 1000) continue
    const late = await slow(width, height, path, 6000)
    await word(late, width + " before the tap", "Update to 0.2.51")
    await part(late, "all").click()
    await word(late, width + " at the tap", "Connecting")
    await late.screenshot({path: proof + "/wave21-connecting-" + width + ".png"})
    await late.waitForTimeout(5300)
    await word(late, width + " after 5 s", "Not connected. Tap again.")
    await late.screenshot({path: proof + "/wave21-not-connected-" + width + ".png"})
    await nothing(late, width + " a tap of 6 s")
    // The connection breaks before Ontic hears a tap that went out.
    late.until = Date.now() + 60000
    await late.evaluate(() => { liveSocket.getSocket().conn.send = () => {} })
    await part(late, "all").click()
    await late.waitForTimeout(300)
    await late.evaluate(() => { liveSocket.disconnect(); setTimeout(() => liveSocket.connect(), 1500) })
    await late.waitForTimeout(500)
    await word(late, width + " cut off", "Not connected. Tap again.")
    late.until = 0
    await nothing(late, width + " a tap that was cut off")
    await late.close()

    const hidden = await slow(width, height, path, 2500)
    await part(hidden, "all").click()
    const visible = on => hidden.evaluate(on => {
      Object.defineProperty(document, "hidden", {configurable: true, value: !on})
      document.dispatchEvent(new Event("visibilitychange"))
    }, on)
    await visible(false)
    await visible(true)
    await word(hidden, width + " hidden in between", "Not connected. Tap again.")
    await nothing(hidden, width + " a page that was hidden")
    await hidden.close()

    const other = await slow(width, height, path, 3500)
    await part(other, "all").click()
    await act("update-moves")
    await nothing(other, width + " an offer that changed")
    await other.close()
    await act("update-back")
  }

  // One tap on a phone, and a desk that follows it on another page: this machine goes last,
  // fails, and takes the build on Retry. The phone taps before it is connected, and so does
  // the desk that tries again.
  const tabs = []
  for (const [width, height, path] of [[1512, 945, "/chat/triage-pm"], [1440, 900, "/"], [390, 844, "/"]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "dark"
    })
    tab.setDefaultTimeout(10000)
    // One of them has the narrowest sidebar.
    if (width === 1440) await tab.addInitScript(() => localStorage.setItem("ontic:rail-width", "260"))
    await tab.goto(new URL(path, page.url()).href)
    await connected(tab)
    await part(tab, "all").waitFor()
    tabs.push([width, tab])
  }
  const once = (tab, name) => { if (tab.updates !== 1) misses.push(name + " asked " + tab.updates + " times") }
  const all = async (what, words) => {
    for (const [width, tab] of tabs) {
      await part(tab, "says").filter({hasText: words}).waitFor().catch(() => misses.push(width + " never says " + words))
      await tab.waitForTimeout(400)
      await whole(tab, width + " " + what)
      await tab.screenshot({path: proof + "/wave21-" + what + "-" + width + ".png"})
    }
  }
  const phone = await slow(390, 844, "/", 1000)
  await part(phone, "all").click()
  await part(phone, "all").click()
  await word(phone, "the phone at the tap", "Connecting")
  await all("going-first", "Updating 1 of 3")
  once(phone, "a tap of 1 s")
  await phone.close()
  await act("update-there")
  await all("going-next", "Updating 2 of 3")
  await act("update-fails")
  await all("stopped", "homebox failed, attic offline")
  await part(tabs[0][1], "more").click()
  await tabs[0][1].waitForTimeout(500)
  await tabs[0][1].screenshot({path: proof + "/wave21-stopped-open-1512.png"})
  await tabs[0][1].keyboard.press("Escape")
  const desk = await slow(1440, 900, "/", 1000)
  await desk.click("#update-retry")
  await word(desk, "Retry at the tap", "Connecting")
  await act("update-goes")
  once(desk, "a Retry of 1 s")
  await desk.close()
  await all("retried", "Updating 2 of 3")
  await act("update-done")
  await all("done", "All on 0.2.51")
  // It goes by itself after a few seconds.
  for (const [width, tab] of tabs) {
    await tab.waitForFunction(() => !document.querySelector("#update-button, #bench-update-button, #phone-update-button"), null, {timeout: 9000})
      .catch(() => misses.push(width + " still says All on 0.2.51"))
  }
  for (const [, tab] of tabs) await tab.close()
  if (misses.length) throw Error(misses.join(" | "))
}
