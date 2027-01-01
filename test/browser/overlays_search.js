// Run with playwright-cli run-code on a signed-in lane thread with Evidence, a ticket chip,
// and eleven distinct replies containing "checkpoint". Never send a Stop.
async page => {
  const storageState = await page.context().storageState()
  const tab = await page.context().browser().newPage({
    storageState, viewport: {width: 1440, height: 900}, hasTouch: true, reducedMotion: "reduce"
  })
  tab.setDefaultTimeout(15000)
  const check = (ok, message) => { if (!ok) throw Error(message) }
  const visible = selector => tab.locator(selector).waitFor()
  const closed = selector => tab.locator(selector).waitFor({state: "hidden"})
  const escape = () => tab.keyboard.press("Escape")
  const ticket = "#bw-quick-drawer"
  const openTickets = async () => {
    await tab.keyboard.press("ControlOrMeta+b")
    await visible(ticket)
  }
  const frame = () => tab.evaluate(() => new Promise(resolve =>
    requestAnimationFrame(() => requestAnimationFrame(() => resolve()))))
  try {
    const origin = await page.evaluate(() => location.origin)
    await tab.goto(origin + "/tickets?ticket=local:ont-ab12")
    await visible("#ticket-panel-host[data-inline] #ticket-panel:focus-within")
    await tab.evaluate(() => {
      window.panelCloses = 0
      document.getElementById("ticket-panel-host").addEventListener("ontic:close-ticket-panel", () => window.panelCloses++)
    })
    await tab.locator("#rail-settings").focus()
    await visible("#rail-settings:focus")
    await escape()
    check(await tab.evaluate(() => window.panelCloses === 0), "Escape outside closed the inline Ticket panel")
    await tab.locator("#close-ticket-panel").focus()
    await escape()
    await closed("#ticket-panel")

    await tab.goto(page.url())
    await visible(".phx-connected #composer-input")
    await tab.evaluate(() => {
      // Show the real Stop on an idle fixture and intercept before LiveView.
      const composer = document.getElementById("composer")
      if (composer.dataset.running === "true") throw Error("Use an idle lane")
      window.liveSocket.js().setAttribute(composer, "data-running", "true")
      window.stops = 0
      window.addEventListener("click", event => {
        if (!event.target.closest("#composer-stop")) return
        event.stopImmediatePropagation()
        event.preventDefault()
        window.stops++
      }, true)
    })
    await visible("#composer-stop")
    const stops = async n => check(await tab.evaluate(() => window.stops) === n, "Expected " + n + " Stops")
    await tab.locator("#entries a[id^=run-][id$=-evidence]").last().click()
    await visible("#evidence-drawer:focus-within")
    await escape()
    await closed("#evidence-drawer")
    await stops(0)
    await escape()
    await stops(1)

    await tab.locator("#entries button[data-ticket]").last().click()
    await visible("#ticket-drawer:focus-within")
    await visible("#ticket-drawer-open")
    const dependency = tab.locator("#ticket-drawer-description button[data-ticket]").first()
    if (await dependency.count()) {
      const original = await tab.locator("#ticket-drawer-open").getAttribute("href")
      await dependency.click()
      await visible("#ticket-drawer-back")
      await escape()
      await visible('#ticket-drawer-open[href="' + original + '"]')
      await closed("#ticket-drawer-back")
      await stops(1)
    }
    // Borrow a real hooked menu for the ticket detail fixture.
    const menu = await tab.evaluate(() => {
      const el = document.querySelector('[data-kind=menu][data-state=closed]')
      const marker = document.createComment("menu")
      el.replaceWith(marker)
      document.getElementById("ticket-drawer").append(el)
      window.restoreMenu = () => marker.replaceWith(el)
      el.dataset.state = "open"
      return "#" + el.id
    })
    await visible(menu + " [role=menu]")
    await escape()
    await closed(menu + " [role=menu]")
    await visible("#ticket-drawer")
    await stops(1)
    await tab.evaluate(() => window.restoreMenu())
    await escape()
    await closed("#ticket-drawer")
    await stops(1)
    await escape()
    await stops(2)

    await tab.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
    await visible("#thread-inspector:focus-within")
    await tab.locator("#composer-input").focus()
    await escape()
    await stops(3)
    await visible("#thread-inspector")
    await tab.locator("#inspector-close").focus()
    await escape()
    await closed("#thread-inspector")
    await stops(3)
    await tab.evaluate(() => window.liveSocket.js().removeAttribute(document.getElementById("composer"), "data-running"))

    await tab.keyboard.press("ControlOrMeta+f")
    const find = tab.locator("#thread-find-input")
    await find.focus()
    await find.evaluate(el => {
      window.blurs = 0
      window.seenMatches = new Set()
      window.addEventListener("phx:thread-find:reveal", e => { window.matchId = e.detail.id })
      el.addEventListener("blur", () => window.blurs++)
    })
    await find.fill("checkpoint")
    for (let i = 1; i <= 11; i++) {
      if (i > 1) await tab.keyboard.press("Enter")
      await tab.waitForFunction(n =>
        document.querySelector("#thread-find-count").textContent.trim().startsWith(n + " of "), i)
      await tab.waitForFunction(() => {
        const entry = document.getElementById(window.matchId)
        if (!entry || window.seenMatches.has(entry.id)) return false
        const range = CSS.highlights.get("thread-find")?.values().next().value
        if (!range || !entry.contains(range.startContainer) || range.toString().toLowerCase() !== "checkpoint") return false
        const rect = range.getBoundingClientRect()
        const top = document.getElementById("thread-find").getBoundingClientRect().bottom
        const bottom = document.getElementById("composer-dock").getBoundingClientRect().top
        if (!rect.height || rect.top < top || rect.bottom > bottom) return false
        window.seenMatches.add(entry.id)
        return true
      })
      await frame()
      check(await find.evaluate(el => !window.blurs && document.activeElement === el), "Lost Find focus at " + i)
    }
    await escape()
    await closed("#thread-find-input")

    // On the phone Search sits in the thread's More.
    await tab.setViewportSize({width: 390, height: 844})
    await tab.locator("#thread-more-toggle").tap()
    await tab.locator("#thread-more[data-state=open] #thread-more-search").waitFor()
    await tab.evaluate(() => {
      window.addEventListener("click", () => { window.firstFocus = document.activeElement.id }, {once: true})
    })
    await tab.locator("#thread-more-search").tap()
    check(await tab.evaluate(() => window.firstFocus === "palette-query"), "Search focused too late")
    const query = tab.locator("#palette-query")
    await query.fill("a")
    await visible('#palette-content[data-query=a] [aria-selected=true]')
    await query.evaluate(el => {
      window.picks = 0
      document.querySelector("#palette-options").addEventListener("click", () => window.picks++, true)
      // Before the server answers, an edit may select only a local hit for the new words
      // (a request that waits, a place, an action or a rail thread such as bw-1a1), never a
      // row of the last query.
      const fresh = text => {
        el.value = text
        el.dispatchEvent(new Event("input", {bubbles: true}))
        const picked = [...document.querySelectorAll("#palette-options [aria-selected=true]")]
        const id = el.getAttribute("aria-activedescendant")
        if (!id) return !picked.length
        return picked.length === 1 && picked[0].id === id &&
          !!picked[0].closest("#palette-waiting, #palette-here, #palette-places, #palette-local-threads, #palette-actions") &&
          (picked[0].dataset.request || picked[0].dataset.label).toLowerCase().includes(text)
      }
      if (!fresh("b")) throw Error("Stale selection")
      // Nothing local holds zq, so the last query's rows on screen must stay out of reach.
      if (!fresh("zq") || el.hasAttribute("aria-activedescendant")) throw Error("Stale selection")
      for (const key of ["ArrowDown", "Enter"]) {
        el.dispatchEvent(new KeyboardEvent("keydown", {key, bubbles: true, cancelable: true}))
      }
    })
    await visible('#palette-content[data-query=zq] #palette-results')
    check(await tab.evaluate(() => window.picks === 0), "Stale Enter opened an old result")
    await tab.evaluate(() => {
      Object.defineProperty(visualViewport, "height", {configurable: true, value: 460})
      visualViewport.dispatchEvent(new Event("resize"))
    })
    await frame()
    check((await query.boundingBox()).y >= 0, "Search above visible viewport")
    await escape()
    await closed("#palette")
    await openTickets()
    await tab.evaluate(() => {
      const toast = document.createElement("div")
      toast.textContent = "Saved"
      toast.style.height = "44px"
      document.getElementById("toasts").append(toast)
    })
    await frame()
    // The sheet takes all the height over the keyboard. Its search field has the cursor.
    const toast = await tab.locator("#toasts").boundingBox()
    const close = await tab.locator("#bwq-close").boundingBox()
    const field = await tab.locator("#bwq-filters-q").boundingBox()
    check(toast.height >= 44 && toast.y >= Math.max(close.y + close.height, field.y + field.height) && toast.y + toast.height <= 460,
      "Toast overlaps the sheet's top row, its field or the keyboard")
    await tab.evaluate(() => {
      delete visualViewport.height
      visualViewport.dispatchEvent(new Event("resize"))
    })
    await frame()
    const grab = tab.locator(ticket + " > [data-sheet-grab]")
    const bar = await grab.locator("> span").boundingBox()
    check((await grab.boundingBox()).height === 44 && bar.width === 36 && bar.height === 4, "Grab geometry")
    // Use event timestamps so a busy host cannot turn a flick into a slow drag.
    const gesture = events => grab.evaluate((el, events) => {
      for (const [type, pointerId, clientY, timeStamp] of events) {
        const event = new PointerEvent(type, {pointerId, clientY, pointerType: "touch", isPrimary: pointerId === 1, bubbles: true})
        Object.defineProperty(event, "timeStamp", {value: timeStamp})
        el.dispatchEvent(event)
      }
    }, events)
    const drag = (dy, duration) => gesture([
      ["pointerdown", 1, 200, 0], ["pointermove", 1, 200 + dy / 2, duration / 2],
      ["pointerup", 1, 200 + dy, duration]
    ])
    const start = (await tab.locator(ticket).boundingBox()).height
    await gesture([
      ["pointerdown", 1, 200, 0], ["pointerdown", 2, 230, 20],
      ["pointerup", 2, 230, 40], ["pointerup", 1, 200, 50]
    ])
    await frame()
    check((await tab.locator(ticket).boundingBox())?.height === start, "Two stationary fingers moved the sheet")
    await gesture([
      ["pointerdown", 1, 200, 0], ["pointermove", 1, 150, 20],
      ["pointercancel", 1, 150, 30], ["pointerup", 1, 240, 40]
    ])
    await frame()
    check((await tab.locator(ticket).boundingBox())?.height === start, "Cancelled drag changed detent")
    await drag(60, 500)
    await frame()
    check((await tab.locator(ticket).boundingBox()).height === start, "Slow drag changed detent")
    await gesture([["pointerdown", 1, 200, 0], ["pointermove", 2, 100, 10]])
    check((await tab.locator(ticket).boundingBox()).height === start, "Another pointer resized the sheet")
    await gesture([
      ["pointercancel", 2, 100, 20], ["pointerup", 2, 230, 30],
      ["pointermove", 1, 170, 40], ["pointerup", 1, 140, 60]
    ])
    await frame()
    check((await tab.locator(ticket).boundingBox()).height > start, "Up flick stayed short")
    await drag(60, 60)
    await closed(ticket)
    return "Escape, Search, Find, toast and sheet checks passed"
  } finally {
    await tab.close()
  }
}
