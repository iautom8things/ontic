// playwright-cli run-code on a signed-in, idle lane thread. Only the tab's DOM changes.
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const frames = () => page.evaluate(() => new Promise(resolve =>
    requestAnimationFrame(() => requestAnimationFrame(() => resolve()))))
  const resize = async (width, height) => {
    await page.setViewportSize({width, height})
    await frames()
  }
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const shot = name => page.screenshot({path: proof + "/" + name + ".png"})
  const gap = () => page.locator("#main").evaluate(s => s.scrollHeight - s.clientHeight - s.scrollTop)
  const pill = page.locator("#thread-return")
  const read = async distance => {
    await page.locator("#main").evaluate((s, distance) => {
      s.dispatchEvent(new WheelEvent("wheel", {deltaY: -distance}))
      s.scrollTop -= distance
    }, distance)
    await frames()
  }
  const atDock = () => page.evaluate(() => {
    const y = document.querySelector("#composer-dock").getBoundingClientRect().top
    const row = document.elementFromPoint(innerWidth / 2, y - 2)?.closest("[data-line]")
    return row && [row.dataset.line, row.getBoundingClientRect().bottom - y]
  })
  const results = []
  for (const width of [390, 1440]) {
    await resize(width, 844)
    await page.reload()
    await page.waitForSelector(".phx-connected #thread-pending", {state: "attached", timeout: 30000})
    await page.waitForSelector("#loading-history", {state: "detached", timeout: 30000})
    await page.evaluate(() => {
      const entries = document.querySelector("#entries")
      for (let i = 1; i <= 200; i++) {
        const row = document.createElement("p")
        row.dataset.line = i
        row.className = "py-3 text-body"
        row.textContent = "Reading notes · " + i
        entries.append(row)
      }
      document.querySelector("#main").dispatchEvent(new CustomEvent("thread:send", {detail: {message_id: "probe"}}))
    })
    await frames()
    check(await gap() <= 1 && await pill.evaluate(el => el.inert), "hidden at end")
    if (width === 390) {
      await resize(width, 460)
      const end = await page.evaluate(() => document.querySelector("#composer-dock").getBoundingClientRect().top -
        document.querySelector("[data-line='200']").getBoundingClientRect().bottom)
      check(end >= -1 && end <= 8, "follow gap " + end)
      await shot("follow-390")
      await resize(width, 844)
      await read(600)
      const before = await gap()
      await page.evaluate(() => window.dispatchEvent(new CustomEvent("phx:composer:sent", {detail: {message_id: "probe"}})))
      await frames()
      check(Math.abs(before - 600) <= 1 && Math.abs(await gap() - before) <= 1, "late acknowledgment")
      check(await pill.evaluate(el => el.inert), "under one viewport")
      const anchor = await atDock()
      for (const height of [460, 844]) {
        await resize(width, height)
        const now = await atDock()
        check(anchor && now && anchor[0] === now[0] && Math.abs(anchor[1] - now[1]) <= 2,
          "anchor " + JSON.stringify([anchor, now]))
        if (height === 460) await shot("reading-390")
      }
      results.push({end, anchor, before})
      await page.evaluate(() => window.dispatchEvent(new CustomEvent("phx:composer:sent", {detail: {message_id: "legacy"}})))
      await frames()
      check(await gap() <= 1, "acknowledgment without tap")
    }
    await read(1800)
    // The pill shows 150 ms (PILL_SHOW_DELAY_MS) after a scroll leaves the end, so a flick never flashes it.
    const shown = await page.waitForFunction(() => !document.querySelector("#thread-return").inert, null,
      {timeout: 1000}).then(() => true, () => false)
    check(shown && await pill.evaluate(el => getComputedStyle(el.lastElementChild).display === "none"), "idle")
    await pill.evaluate(el => {
      el.dataset.running = "true"
      const waiting = document.createElement("section")
      waiting.id = "reading-ask"
      waiting.dataset.status = "pending"
      waiting.dataset.pill = "Review changes"
      waiting.className = "flex justify-end"
      waiting.innerHTML = '<button class="p-3">Review changes</button>'
      document.querySelector("#entries").append(waiting)
    })
    await page.waitForSelector("#ask-pill-button")
    await page.waitForFunction(() => getComputedStyle(document.querySelector("#thread-return")).opacity === "1")
    for (const colorScheme of ["light", "dark"]) {
      await page.emulateMedia({colorScheme})
      await frames()
      await page.evaluate(() => Promise.allSettled(document.getAnimations()
        .filter(animation => animation instanceof CSSTransition)
        .map(animation => animation.finished)))
      await shot("pill-" + width + "-" + colorScheme)
    }
    const clear = () => pill.evaluate(el => {
      const b = el.querySelector("button").getBoundingClientRect()
      return [...document.querySelectorAll("#composer-dock, #ask-pill, section[data-status=pending] button, #pending-approvals button")]
        .every(node => {
          const r = node.getBoundingClientRect()
          return r.left >= b.right || r.right <= b.left || r.top >= b.bottom || r.bottom <= b.top
        })
    })
    check(await clear(), "ask and composer clearance")
    const size = await pill.evaluate(el => {
      const b = el.querySelector("button").getBoundingClientRect()
      return [b.width, b.height, document.querySelector("#composer-dock").getBoundingClientRect().top - b.bottom,
        el.lastElementChild.offsetWidth]
    })
    check(size[0] === 44 && size[1] === 44 && Math.abs(size[2] - 8) <= 1 && size[3] > 0, "live geometry " + size)
    if (width === 390) {
      await pill.evaluate(el => {
        const b = el.getBoundingClientRect()
        const bar = document.createElement("div")
        bar.id = "pending-approvals"
        bar.style.cssText = "position:fixed;top:" + b.top + "px;right:0"
        bar.innerHTML = '<button style="height:44px;width:130px">Allow once</button>'
        document.querySelector("#thread").prepend(bar)
      })
      await frames()
      check(await clear() && await pill.evaluate(el => !el.inert), "pinned approval clearance")
      await shot("approval-390")
      await page.locator("#pending-approvals").evaluate(el => el.remove())
      await page.locator("#reading-ask").evaluate(row => {
        row.style.height = "240px"
        row.style.alignItems = "end"
        document.querySelector("[data-line='190']").after(row)
      })
      await page.locator("#ask-pill-button").click()
      await page.waitForFunction(() => {
        const action = document.querySelector("#reading-ask button").getBoundingClientRect()
        return !document.querySelector("#ask-pill-button") &&
          action.bottom <= document.querySelector("#composer-dock").getBoundingClientRect().top &&
          action.top >= document.querySelector("#thread-top").getBoundingClientRect().bottom
      }, null, {timeout: 3000})
      await page.locator("#reading-ask").evaluate(row => row.removeAttribute("style"))
      await read(1800)
    }
    await page.evaluate(() => {
      const row = document.querySelector("section[data-pill][data-status=pending]")
      document.querySelector("[data-line='155']").after(row)
      const s = document.querySelector("#main")
      s.scrollTop += row.getBoundingClientRect().bottom - document.querySelector("#composer-dock").getBoundingClientRect().top + 8
    })
    await page.waitForSelector("#ask-pill-button", {state: "detached", timeout: 30000})
    await frames()
    check(await clear(), "waiting controls")
    await page.locator("#composer-input").evaluate(el => el.focus({preventScroll: true}))
    await page.locator("#return-live").click()
    await frames()
    check(await gap() <= 1 && await page.locator("#composer-input").evaluate(el => el === document.activeElement), "return and focus")
    // Simulate Safari without scrollend, including growth during a glide.
    await page.emulateMedia({reducedMotion: "no-preference"})
    await page.evaluate(() => {
      document.addEventListener("scrollend", e => e.stopImmediatePropagation(), true)
    })
    const writes = await page.evaluate(async () => {
      const s = document.querySelector("#main")
      const prop = Object.getOwnPropertyDescriptor(Element.prototype, "scrollTop")
      const counts = [0]
      let glides = 0
      const frame = () => new Promise(requestAnimationFrame)
      const record = () => counts[counts.length - 1]++
      Object.defineProperty(s, "scrollTop", {configurable: true, get: prop.get,
        set(value) { record(); prop.set.call(this, value) }})
      const scrollTo = s.scrollTo
      s.scrollTo = function(...args) { record(); glides++; scrollTo.apply(this, args) }
      let next
      const height = s.clientHeight
      try {
        // Count from the start of each frame through ResizeObserver delivery.
        const tick = () => { counts.push(0); next = requestAnimationFrame(tick) }
        next = requestAnimationFrame(tick)
        s.style.maxHeight = (height - 120) + "px"
        window.dispatchEvent(new CustomEvent("phx:thread:follow"))
        await frame()
        await frame()
        const jumped = s.clientHeight === height - 120 && glides === 0 && s.scrollHeight - s.clientHeight - s.scrollTop <= 1
        s.style.maxHeight = ""
        await frame()
        await frame()
        for (let i = 0; i < 5; i++) {
          for (let j = 0; j < 10; j++) {
            document.querySelector("#entries").append(document.createElement("br"))
            window.dispatchEvent(new CustomEvent("phx:thread:follow"))
          }
          await frame()
        }
        return {counts, jumped, glides}
      } finally {
        cancelAnimationFrame(next)
        s.style.maxHeight = ""
        delete s.scrollTop
        delete s.scrollTo
      }
    })
    check(writes.jumped && writes.glides > 0 && Math.max(...writes.counts) === 1,
      "stream and resize writes " + JSON.stringify(writes))
    await page.waitForFunction(() => {
      const s = document.querySelector("#main")
      return s.scrollHeight - s.clientHeight - s.scrollTop <= 1
    })
    await page.evaluate(() => {
      document.querySelector("#entries").append(document.createElement("br"))
      window.dispatchEvent(new CustomEvent("phx:thread:follow"))
    })
    await page.waitForFunction(() => {
      const s = document.querySelector("#main")
      return s.scrollHeight - s.clientHeight - s.scrollTop <= 1
    }, null, {timeout: 3000})
    results.push({width, size, writes})
  }
  return results
}
