// The one Update button stands bottom right on every page and on nothing they tap: not the
// composer, a card over it, the Inspector, a toast or the tab bar. Nothing moves when it comes,
// and the end of every page scrolls clear of it.
async (page, {act}) => {
  await act("update-on")
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  const paths = ["/", "/threads", "/projects", "/projects/triage", "/workers", "/prs", "/artifacts", "/schedules",
    "/tickets", "/agents", "/evals", "/memory", "/sessions", "/domains", "/settings", "/instances", "/usage", "/look", "/updates"]
  for (const [width, height, scheme] of [[1440, 900, "dark"], [1694, 1022, "dark"], [1440, 900, "light"], [390, 844, "dark"], [390, 844, "light"]]) {
    const name = width + "-" + scheme
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: scheme
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => misses.push(name + " page error: " + error.message.slice(0, 200)))
    const show = async what => { await act("update-" + what); await tab.waitForTimeout(500) }
    const shot = what => tab.screenshot({path: proof + "/wave21-" + what + "-" + name + ".png"})
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #shell-update", {state: "attached"})
      await tab.waitForTimeout(1000)
    }
    // What of `sel` the button lies on.
    const under = sel => tab.evaluate(sel => {
      const b = document.getElementById("update-button")?.getBoundingClientRect()
      if (!b) return ["no button"]
      const hits = [...document.querySelectorAll(sel)].filter(e => {
        const r = e.getBoundingClientRect()
        return !e.closest("#shell-update, [inert]") && e.checkVisibility() && r.width && r.height &&
          r.left < b.right && r.right > b.left && r.top < b.bottom && r.bottom > b.top
      }).map(e => e.id || e.tagName + " " + e.textContent.trim().slice(0, 30))
      return b.left < 0 || b.right > innerWidth || b.bottom > innerHeight ? [...hits, "the screen's edge"] : hits
    }, sel)
    const clear = async (what, sel) => {
      const hits = await under(sel)
      if (hits.length) { misses.push(name + " " + what + " lies on " + hits.join(", ")); await shot("on-" + what.replace(/\W+/g, "-")) }
    }
    const places = () => tab.evaluate(() => JSON.stringify([...document.querySelectorAll("#main, #page-head, #composer, #dock-band, #entries > *:last-child, #tabbar, #rail-frame")]
      .map(e => { const r = e.getBoundingClientRect(); return [e.id, Math.round(r.x), Math.round(r.y), Math.round(r.width)] }).concat([["scroll", document.querySelector("#main").scrollTop]])))
    const still = async what => {
      await show("hide")
      const was = await places()
      await show("show")
      const now = await places()
      if (was !== now) misses.push(name + " " + what + " moved: " + was + " then " + now)
    }
    const fixed = "#composer, #dock-band button, #thread-inspector, #tabbar, #toasts > *, #thread-return"
    try {
      for (const path of paths) {
        await open(path)
        await still(path)
        await clear(path, fixed)
        await tab.evaluate(() => document.querySelector("#main").scrollTo(0, 1e6))
        await tab.waitForTimeout(250)
        await clear("the end of " + path, "#main button, #main a, #main input, #main summary, #main select, #main textarea")
      }
      await open("/chat/triage-pm")
      await tab.waitForSelector("#loading-history", {state: "detached"})
      await tab.waitForTimeout(800)
      await still("a thread")
      await clear("a thread", fixed)
      await shot("thread")
      await tab.evaluate(() => document.querySelector("#main").scrollTo(0, 1e6))
      await tab.waitForTimeout(400)
      await clear("the end of a thread", "#entries button, #entries a, #entries summary")
      await tab.mouse.move(width / 2 + 100, height / 2)
      for (let i = 0; i < 12; i++) {
        await tab.mouse.wheel(0, -400)
        await tab.waitForTimeout(60)
      }
      await tab.locator("#thread-return:not([inert])").waitFor()
      await clear("a thread scrolled up", fixed)
      await shot("thread-up")
      await tab.click("#return-live")
      if (width > 800) {
        await tab.click("#inspector-toggle")
        await tab.waitForTimeout(1000)
        await clear("the Inspector", fixed)
        await shot("inspector")
      }
      await open("/")
      await shot("offer")
      await tab.click("#update-more")
      await tab.locator("#update-approves").waitFor()
      await tab.waitForTimeout(400)
      await shot("open")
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
    tab.setDefaultTimeout(10000)
    tab.updates = 0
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
    await tab.locator("#update-all, #update-retry").first().waitFor()
    tab.until = Date.now() + hold
    return tab
  }
  const connected = tab => tab.waitForSelector("[data-phx-main].phx-connected", {state: "attached"})
  const word = async (tab, name, words) => {
    if (!await tab.locator("#update-button").getByText(words, {exact: true}).isVisible()) misses.push(name + " does not say " + words)
  }
  const nothing = async (tab, name) => {
    await connected(tab)
    await tab.waitForTimeout(1500)
    if (tab.updates || !await tab.locator("#update-all").isVisible()) misses.push(name + " started the update")
    if (await tab.evaluate(() => document.documentElement.dataset.updateTap)) misses.push(name + " still says so once it is connected")
  }
  for (const [width, height] of [[1440, 900], [390, 844]]) {
    for (const path of ["/", "/chat/triage-pm"]) {
      const early = await slow(width, height, path, 3000)
      await early.waitForTimeout(300)
      const spot = () => early.evaluate(() => {
        const b = document.getElementById("update-button").getBoundingClientRect()
        const on = [...document.querySelectorAll("#composer, #dock-band button, #tabbar")].filter(e => {
          const r = e.getBoundingClientRect()
          return r.width && r.height && r.left < b.right && r.right > b.left && r.top < b.bottom && r.bottom > b.top
        })
        return {on: on.map(e => e.id || e.textContent.trim()).join(", "), at: Math.round(b.left) + "," + Math.round(b.top)}
      })
      const before = await spot()
      await early.screenshot({path: proof + "/wave21-early-" + (path === "/" ? "home" : "thread") + "-" + width + ".png"})
      if (before.on) misses.push(width + " " + path + " before it is connected lies on " + before.on)
      if (await early.evaluate(() => document.querySelector("[data-phx-main].phx-connected"))) misses.push(width + " " + path + " was connected too early")
      await early.close()
    }
    const late = await slow(width, height, "/", 6000)
    await word(late, width + " before the tap", "Update to 0.2.51")
    await late.click("#update-all")
    await word(late, width + " at the tap", "Connecting")
    await late.screenshot({path: proof + "/wave21-connecting-" + width + ".png"})
    await late.waitForTimeout(5300)
    await word(late, width + " after 5 s", "Not connected. Tap again.")
    await late.screenshot({path: proof + "/wave21-not-connected-" + width + ".png"})
    await nothing(late, width + " a tap of 6 s")
    // The connection breaks before Ontic hears a tap that went out.
    late.until = Date.now() + 60000
    await late.evaluate(() => { liveSocket.getSocket().conn.send = () => {} })
    await late.click("#update-all")
    await late.waitForTimeout(300)
    await late.evaluate(() => { liveSocket.disconnect(); setTimeout(() => liveSocket.connect(), 1500) })
    await late.waitForTimeout(500)
    await word(late, width + " cut off", "Not connected. Tap again.")
    late.until = 0
    await nothing(late, width + " a tap that was cut off")
    await late.close()

    const hidden = await slow(width, height, "/", 2500)
    await hidden.click("#update-all")
    const visible = on => hidden.evaluate(on => {
      Object.defineProperty(document, "hidden", {configurable: true, value: !on})
      document.dispatchEvent(new Event("visibilitychange"))
    }, on)
    await visible(false)
    await visible(true)
    await word(hidden, width + " hidden in between", "Not connected. Tap again.")
    await nothing(hidden, width + " a page that was hidden")
    await hidden.close()

    const other = await slow(width, height, "/", 3500)
    await other.click("#update-all")
    await act("update-moves")
    await nothing(other, width + " an offer that changed")
    await other.close()
    await act("update-back")
  }

  // One tap on a phone, and a desk that follows it on another page: this machine goes last,
  // fails, and takes the build on Retry. The phone taps before it is connected, and so does
  // the desk that tries again.
  const tabs = []
  for (const [width, height, path] of [[1694, 1022, "/chat/triage-pm"], [1440, 900, "/"], [390, 844, "/"]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "dark"
    })
    tab.setDefaultTimeout(10000)
    await tab.goto(new URL(path, page.url()).href)
    await connected(tab)
    await tab.locator("#update-all").waitFor()
    tabs.push([width, tab])
  }
  const once = (tab, name) => { if (tab.updates !== 1) misses.push(name + " asked " + tab.updates + " times") }
  const all = async (what, words) => {
    for (const [width, tab] of tabs) {
      await tab.locator("#update-says", {hasText: words}).waitFor().catch(() => misses.push(width + " never says " + words))
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/wave21-" + what + "-" + width + ".png"})
    }
  }
  const phone = await slow(390, 844, "/", 1000)
  await phone.click("#update-all")
  await phone.click("#update-all")
  await word(phone, "the phone at the tap", "Connecting")
  await all("going-first", "Updating 1 of 3")
  once(phone, "a tap of 1 s")
  await phone.close()
  await act("update-there")
  await all("going-next", "Updating 2 of 3")
  await act("update-fails")
  await all("stopped", "homebox failed, attic offline")
  await tabs[0][1].click("#update-more")
  await tabs[0][1].waitForTimeout(500)
  await tabs[0][1].screenshot({path: proof + "/wave21-stopped-open-1694.png"})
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
  for (const [, tab] of tabs) await tab.close()
  if (misses.length) throw Error(misses.join(" | "))
}
