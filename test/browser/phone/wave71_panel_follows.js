// The tabs of the phone's panel move with the finger (ontic.web.threads.req.panel_swipe): in no frame
// does the sheet jump, the place go empty or the movement turn back, here and on a linked thread.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-artifacts-beside")
  for (const reducedMotion of ["no-preference", "reduce"]) {
    const tab = await page.context().browser().newPage({storageState, viewport: {width: 390, height: 664}, hasTouch: true, isMobile: true, reducedMotion})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    let at = ""
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    // A finger over `way` px, a step each frame, and what every frame shows until all is at rest.
    const swipe = (way, {steps = 12, hold = 0, rest = 900} = {}) => tab.evaluate(async ({way, steps, hold, rest}) => {
      const frame = () => new Promise(requestAnimationFrame), wait = ms => new Promise(done => setTimeout(done, ms))
      const x = way < 0 ? 300 : 90, y = 420, on = document.elementFromPoint(x, y), seen = []
      const send = (type, x) => on.dispatchEvent(Object.assign(new Event(type, {bubbles: true}), {touches: type === "touchend" ? [] : [{clientX: x, clientY: y}]}))
      const look = at => {
        const sheets = [...document.querySelectorAll("#thread-workbench, .o-inspector")].filter(el => !el.inert && el.checkVisibility({visibilityProperty: true}) && !el.closest(".o-slide"))
        const pages = [...document.querySelectorAll(".o-slide:not([hidden]) > div")].map(el => el.getBoundingClientRect().left)
        seen.push({at, t: Math.round(performance.now()), top: sheets.map(el => Math.round(el.getBoundingClientRect().top)).join(), pages: pages.map(Math.round), lit: sheets[0]?.querySelector(".o-phone-tabs [aria-checked=true]")?.title.split(".")[0]})
      }
      // A finger presses before it moves, and a press outside a sheet closes it.
      on.dispatchEvent(new PointerEvent("pointerdown", {bubbles: true, cancelable: true, pointerType: "touch", isPrimary: true, clientX: x, clientY: y}))
      send("touchstart", x)
      let slowest = 0
      for (let n = 1; n <= steps; n++) {
        const from = performance.now()
        send("touchmove", x + way * n / steps)
        slowest = Math.max(slowest, performance.now() - from)
        await frame()
        look(way * n / steps)
      }
      if (hold) { await wait(hold); send("touchmove", x + way); window.held = true; while (window.held) await wait(20) }
      send("touchend")
      const end = performance.now()
      while (performance.now() - end < rest) { await frame(); look(null) }
      return {seen, slowest: Math.round(slowest), history: history.length}
    }, {way, steps, hold, rest})
    try {
      for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
        at = where + "-" + reducedMotion
        await tab.goto(new URL(path, page.url()).href)
        await tab.locator(".phx-connected #thread-top").waitFor()
        await tab.waitForTimeout(1200)
        await tab.locator("#workbench-toggle").tap()
        await tab.locator("#thread-workbench[data-state=open] .o-phone-tabs").waitFor()
        await tab.waitForTimeout(800)
        // With more than one thing waiting it opens on the list.
        if (!await tab.locator("#workbench-back").count()) await tab.locator("#workbench-rows [data-item]", {hasText: "Send date"}).tap()
        await tab.locator("#workbench-back").waitFor()
        await tab.waitForTimeout(800)
        const entries = await tab.evaluate(() => history.length)
        let first = null
        for (const [way, name] of [[-200, "Artifacts"], [-200, "Decisions"], [-200, "Logs"], [200, "Decisions"], [200, "Artifacts"], [200, "Workbench"]]) {
          const {seen, slowest, history} = await swipe(way)
          const last = seen.at(-1), moved = seen.filter(s => s.pages.length)
          first ??= seen[0].top
          want(last.lit === name && !last.pages.length, "a swipe ends on " + last.lit + " with " + last.pages.length + " pictures, not on " + name)
          want(seen.every(s => s.top === first), name + ": the sheet stands at " + [...new Set(seen.map(s => s.top))] + ", not " + first)
          want(history === entries, name + " adds to the history")
          if (reducedMotion === "reduce") { want(!moved.length, name + " moves with reduced motion"); continue }
          want(moved.length > 20, name + " has " + moved.length + " frames that move")
          const dir = Math.sign(way), led = moved.map(s => s.pages[0] * dir)
          // The picture that leaves goes one way, and the two always meet.
          want(led.every((x, n) => !n || x >= led[n - 1] - 1), name + " turns back: " + led)
          want(moved.every(s => s.pages.length < 2 || Math.abs(Math.abs(s.pages[1] - s.pages[0]) - 390) <= 2), name + " leaves a gap")
          for (const s of moved.filter(s => s.at)) want(Math.abs(Math.abs(s.pages[0]) - Math.max(0, Math.abs(s.at) - 17)) < 20, name + " is at " + s.pages[0] + " under a finger at " + Math.round(s.at))
          want(slowest < 60, name + " holds the finger for " + slowest + " ms")
          console.log("TIMES " + at + " " + name + " slowest step " + slowest + " ms, at rest after " + (moved.at(-1).t - seen.filter(s => s.at).at(-1).t) + " ms")
        }
        if (reducedMotion === "reduce") continue
        // A short way goes back, and so does a slow finger that stops early.
        for (const [way, hold] of [[-40, 0], [-90, 200]]) {
          const run = swipe(way, {hold})
          if (hold) { await tab.waitForFunction(() => window.held); await tab.evaluate(() => { window.held = false }) }
          const {seen} = await run
          want(seen.at(-1).lit === "Workbench" && !seen.at(-1).pages.length, way + " px lead to " + seen.at(-1).lit)
        }
        // Halfway, for the eye.
        for (const [n, name] of ["Artifacts", "Decisions", "Logs"].entries()) {
          const run = swipe(-190, {hold: 200})
          await tab.waitForFunction(() => window.held)
          await tab.screenshot({path: proof + "/follows-" + where + "-" + n + "-" + name + ".png"})
          await tab.evaluate(() => { window.held = false })
          await run
        }
        // Two swipes in a row, the second before the first is at rest.
        await swipe(200, {rest: 60})
        await swipe(200)
        want(await tab.locator(".o-phone-tabs [aria-checked=true]:visible").first().getAttribute("title") === "Artifacts", "two quick swipes do not turn two tabs")
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
    } finally {
      await tab.close()
    }
  }
  // From the button over the message field, with a slow connection, and the second swipe as the first
  // one fades. The panel stays, and no picture outlives it.
  for (const delay of [0, 100, 300]) {
    const at = "quick-" + delay, want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width: 390, height: 664}, hasTouch: true, isMobile: true})
    tab.setDefaultTimeout(10000)
    const cdp = await tab.context().newCDPSession(tab).catch(() => null)
    const point = n => ({x: 310 - 21 * n, y: 420})
    const swipe = async () => {
      if (!cdp) return tab.evaluate(async points => {
        const on = document.elementFromPoint(points[0].x, points[0].y)
        on.dispatchEvent(new PointerEvent("pointerdown", {bubbles: true, cancelable: true, pointerType: "touch", isPrimary: true}))
        for (const [n, {x, y}] of points.entries()) {
          on.dispatchEvent(Object.assign(new Event(n ? "touchmove" : "touchstart", {bubbles: true}), {touches: [{clientX: x, clientY: y}]}))
          await new Promise(requestAnimationFrame)
        }
        on.dispatchEvent(Object.assign(new Event("touchend", {bubbles: true}), {touches: []}))
      }, Array.from({length: 11}, (_, n) => point(n)))
      for (let n = 0; n <= 10; n++) await cdp.send("Input.dispatchTouchEvent", {type: n ? "touchMove" : "touchStart", touchPoints: [point(n)]})
      await cdp.send("Input.dispatchTouchEvent", {type: "touchEnd", touchPoints: []})
    }
    const now = () => tab.evaluate(() => ({
      open: [...document.querySelectorAll("#thread-workbench, .o-inspector")].filter(el => el.dataset.state === "open" && !el.inert && !el.closest(".o-slide")).map(el => el.querySelector(".o-phone-tabs [aria-checked=true]")?.title).join(),
      pictures: document.querySelectorAll(".o-slide:not([hidden])").length, on: !!document.elementFromPoint(195, 420)?.closest(".o-slide"), entries: history.length
    }))
    // A tab they never saw comes with what is in it, and one tab alone is lit until the answer is there.
    const shows = async (words, name) => {
      const seen = await tab.evaluate(async () => {
        const words = document.querySelector(".o-slide:not([hidden]) > :nth-child(2)")?.innerText ?? ""
        let lit = 0
        for (const until = performance.now() + 500; performance.now() < until; await new Promise(requestAnimationFrame))
          lit = Math.max(lit, [...document.querySelectorAll(".o-phone-tabs [aria-checked=true]")].filter(el => !el.closest("[inert]") && el.checkVisibility({visibilityProperty: true})).length)
        return {words, lit, marks: document.querySelectorAll(".o-slide [data-phx-component], .o-slide [data-phx-id]").length}
      })
      want(words.test(seen.words), name + " comes without its content: " + JSON.stringify(seen.words.slice(0, 80)))
      want(!seen.marks, "LiveView would draw in " + seen.marks + " places of a picture")
      want(seen.lit === 1, seen.lit + " tabs are lit on the way to " + name)
    }
    try {
      await tab.goto(new URL("/instances/sparebox/chat/invoice-far", page.url()).href)
      await tab.locator(".phx-connected #thread-top").waitFor()
      await tab.waitForTimeout(1200)
      if (await tab.locator("#ask-pill-button").count()) await tab.locator("#ask-pill-button").tap()
      else await tab.locator("#entries section[data-marker][data-status=pending] button").last().tap()
      await tab.locator("#workbench-back").waitFor()
      await tab.waitForTimeout(700)
      // A zoom with two fingers leaves the sheet where it is, both at rest and while typing,
      // and dismissing the keyboard while still zoomed restores resting height and bottom.
      if (!delay) {
        const zoomed = await tab.evaluate(async () => {
          const sheet = () => document.getElementById("thread-workbench")
          const box = () => { const {x, y, width, height} = sheet().getBoundingClientRect(); return [x, y, width, height].map(Math.round).join() }
          const view = window.visualViewport, was = box(), height = view.height
          const as = values => { for (const [name, value] of Object.entries(values)) Object.defineProperty(view, name, {configurable: true, get: () => value}) }
          const told = async () => { view.dispatchEvent(new Event("resize")); await new Promise(done => setTimeout(done, 400)); return box() }
          as({scale: 2, height: height / 2, offsetTop: 120})
          const during = await told()
          for (const name of ["scale", "height", "offsetTop"]) delete view[name]
          const after = await told()
          const field = sheet().querySelector("textarea")
          field.focus({preventScroll: true})
          as({scale: 1, height: 350, offsetTop: 0})
          document.documentElement.toggleAttribute("data-keyboard-open", true)
          window.dispatchEvent(new Event("ontic:viewport"))
          const kbOpen = await told()
          as({scale: 2, height: 175, offsetTop: 90})
          document.documentElement.toggleAttribute("data-keyboard-open", false)
          window.dispatchEvent(new Event("ontic:viewport"))
          const kbZoomed = await told()
          field.blur()
          await new Promise(done => setTimeout(done, 400))
          const kbDismissedZoomed = box()
          for (const name of ["scale", "height", "offsetTop"]) delete view[name]
          const kbAfter = await told()
          return {was, during, after, kbOpen, kbZoomed, kbDismissedZoomed, kbAfter}
        })
        want(zoomed.during === zoomed.was && zoomed.after === zoomed.was, "a zoom moves the sheet: " + JSON.stringify(zoomed))
        want(zoomed.kbZoomed === zoomed.kbOpen, "a zoom while typing moves the sheet: " + JSON.stringify(zoomed))
        want(zoomed.kbDismissedZoomed === zoomed.was && zoomed.kbAfter === zoomed.was, "dismissing the keyboard while zoomed leaves a gap: " + JSON.stringify(zoomed))
      }
      const entries = (await now()).entries
      if (delay) await tab.evaluate(delay => liveSocket.enableLatencySim(delay), delay)
      await swipe()
      if (delay === 300) await shows(/This thread[^]*\.html/, "Artifacts")
      // The very moment the first one begins to fade, or as soon as it may.
      await tab.waitForFunction(() => { const s = document.querySelector(".o-slide:not([hidden])"); return !s || "leaves" in s.dataset }, null, {polling: "raf"})
      await swipe()
      if (delay === 300) await shows(/Needs you/, "Decisions")
      await tab.waitForTimeout(1500 + 2 * delay)
      const two = await now()
      want(two.open === "Decisions" && !two.pictures && two.entries === entries, "two swipes end on " + JSON.stringify(two))
      // The panel goes while a finger is on it, and then while a picture waits for its tab.
      for (const held of [true, false]) {
        if (!(await now()).open) { await tab.locator("#workbench-toggle").tap(); await tab.waitForTimeout(900 + 2 * delay) }
        if (held) await tab.evaluate(() => {
          const on = document.elementFromPoint(310, 420), send = (type, x) => on.dispatchEvent(Object.assign(new Event(type, {bubbles: true}), {touches: [{clientX: x, clientY: 420}]}))
          send("touchstart", 310); for (const x of [280, 240, 200]) send("touchmove", x)
        })
        else await swipe()
        await tab.evaluate(() => history.back())
        await tab.waitForTimeout(450)
        const gone = await now()
        want(!gone.pictures && !gone.on, "a picture outlives the panel, with the finger " + (held ? "on it: " : "gone: ") + JSON.stringify(gone))
        await tab.waitForTimeout(700 + 2 * delay)
      }
      // A tab that never comes leaves the open one.
      await tab.locator("#workbench-toggle").tap()
      await tab.waitForTimeout(1200 + 2 * delay)
      await tab.evaluate(() => liveSocket.enableLatencySim(4000))
      await swipe()
      await tab.waitForTimeout(1400)
      want(!(await now()).pictures, "a picture stays longer than a second")
    } catch (error) { misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" ")) } finally { await tab.close() }
  }
  // A command and a table too wide for the card scroll under the finger, and two fingers still zoom.
  const tab = await page.context().browser().newPage({storageState, viewport: {width: 390, height: 664}, hasTouch: true, isMobile: true})
  tab.setDefaultTimeout(10000)
  // Chromium takes the touches of a real screen, so there it is the browser that scrolls.
  const cdp = await tab.context().newCDPSession(tab).catch(() => null)
  try {
    for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
      await tab.goto(new URL(path, page.url()).href)
      await tab.locator(".phx-connected #thread-top").waitFor()
      await tab.waitForTimeout(1200)
      await tab.locator("#workbench-toggle").tap()
      await tab.locator("#thread-workbench[data-state=open] .o-phone-tabs").waitFor()
      await tab.waitForTimeout(800)
      if (!await tab.locator("#workbench-back").count()) await tab.locator("#workbench-rows [data-item]", {hasText: "Send date"}).tap()
      await tab.locator("#workbench-back").waitFor()
      const card = ".o-workbench-item:not([hidden]) "
      // As the card of a call draws its command, and as a table stands whose words do not break.
      await tab.locator(card + "[id$=-question]").first().evaluate(el => {
        const line = "invoices send --month january --to every-customer --round only-the-total --copy archive"
        el.insertAdjacentHTML("beforebegin", '<pre class="block min-w-0 max-w-full overflow-x-auto rounded-md bg-well px-3 py-2.5 font-mono text-code whitespace-pre text-ink">' + line + '</pre><div class="md-prose"><div class="md-table"><table style="white-space: nowrap"><tbody><tr><td>' + line + "</td></tr></tbody></table></div></div>")
      })
      await tab.waitForTimeout(600)
      const zooms = await tab.locator("#thread-workbench").evaluate(el => getComputedStyle(el).touchAction)
      if (!zooms.includes("pinch-zoom")) misses.push(where + " two fingers do not zoom: " + zooms)
      for (const what of ["table", "pre"]) {
        const inner = await tab.locator(card + what).first().elementHandle()
        await inner.scrollIntoViewIfNeeded()
        // What scrolls is the table or the code itself, or the box around it.
        const at = () => inner.evaluate(el => { for (; el && !el.matches(".o-workbench-item"); el = el.parentElement) if (el.scrollWidth > el.clientWidth + 1 && /auto|scroll/.test(getComputedStyle(el).overflowX)) return {left: el.scrollLeft, touch: getComputedStyle(el).touchAction}; return {left: 0} })
        const before = await at(), b = await inner.boundingBox()
        if (before.touch !== "auto") misses.push(where + " the " + what + " is no scroller of its own: " + JSON.stringify(before))
        const x = 300, y = Math.max(b.y, 180) + 12
        const points = Array.from({length: 13}, (_, n) => ({x: x - 15 * n, y}))
        if (cdp) {
          for (const [n, point] of points.entries()) { await cdp.send("Input.dispatchTouchEvent", {type: n ? "touchMove" : "touchStart", touchPoints: [point]}); await tab.waitForTimeout(16) }
          await cdp.send("Input.dispatchTouchEvent", {type: "touchEnd", touchPoints: []})
        } else await tab.evaluate(points => {
          const on = document.elementFromPoint(points[0].x, points[0].y)
          points.forEach(({x, y}, n) => on.dispatchEvent(Object.assign(new Event(n ? "touchmove" : "touchstart", {bubbles: true}), {touches: [{clientX: x, clientY: y}]})))
          on.dispatchEvent(Object.assign(new Event("touchend", {bubbles: true}), {touches: []}))
        }, points)
        await tab.waitForTimeout(900)
        const now = await at(), lit = await tab.locator(".o-phone-tabs [aria-checked=true]:visible").first().getAttribute("title")
        if (cdp && !(now.left > 60)) misses.push(where + " the " + what + " scrolled " + now.left + " px")
        if (lit !== "Workbench") misses.push(where + " a finger over the " + what + " leads to " + lit)
        if (cdp) console.log("SCROLLED " + where + " " + what + " " + now.left)
      }
      await tab.screenshot({path: proof + "/follows-wide-" + where + ".png"})
    }
  } catch (error) { misses.push("wide " + error.message.split("\n").slice(0, 3).join(" ")) } finally { await tab.close() }
  if (misses.length) throw new Error(misses.slice(0, 20).join("; "))
}
