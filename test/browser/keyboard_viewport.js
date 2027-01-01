// Run with playwright-cli run-code on a signed-in dev thread with a quota warning.
// New contexts keep the multiline draft and viewport overrides off the caller's page.
async page => {
  const browser = page.context().browser()
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const results = []
  const check = (ok, message, state) => {
    if (!ok) throw Error(message + " " + JSON.stringify(state))
  }

  for (const phone of [true, false]) {
    const width = phone ? 390 : 1440
    const context = await browser.newContext({
      storageState, viewport: {width, height: 844}, isMobile: phone, hasTouch: phone
    })
    try {
      const tab = await context.newPage()
      await tab.goto(page.url())
      await tab.locator(".phx-connected #composer-quota").waitFor({timeout: 45000})
      const input = tab.locator("#composer-input")
      const themeMatches = () => tab.evaluate(() => {
        const color = document.querySelector('meta[name="theme-color"]').content
        return color && color === getComputedStyle(document.documentElement).getPropertyValue("--o-canvas").trim()
      })
      check(await themeMatches(), "Wrong boot color")
      check(await tab.locator("[data-vv-debug]").count() === 0, "Viewport diagnostics enabled by default")
      if (phone) {
        const writes = await input.evaluate(async field => {
          const style = document.documentElement.style
          const set = style.setProperty
          const heights = []
          style.setProperty = function(name, value, priority) {
            if (name === "--o-vv-h") heights.push(value)
            return set.call(this, name, value, priority)
          }
          try {
            const height = value => Object.defineProperty(visualViewport, "height", {configurable: true, value})
            field.blur()
            height(500)
            field.focus()
            // Safari may settle silently after its last resize.
            setTimeout(() => height(460), 150)
            await new Promise(resolve => setTimeout(resolve, 750))
            await new Promise(requestAnimationFrame)
            return {heights, final: style.getPropertyValue("--o-vv-h")}
          } finally {
            delete style.setProperty
          }
        })
        check(writes.final === "460px" && writes.heights.join() === "500px,460px",
          "Missed silent viewport change or repeated a write", writes)
      }
      await input.focus()
      // The strips that step aside while they type (the header's Run free pill
      // and guard, the worker's status, the workers above the card). The rule
      // hides them by id, so a stand-in fills in for one this thread lacks.
      const strips = ["thread-autonomy-pill", "thread-guard", "thread-worker", "composer-above"]
      await tab.evaluate(strips => {
        const stands = document.createElement("div")
        stands.style.cssText = "position: fixed; top: 0; left: 0; width: 1px; height: 1px; overflow: hidden"
        stands.append(document.createElement("span"))
        for (const id of strips.filter(id => !document.getElementById(id))) {
          const stand = document.createElement("div")
          stand.id = id
          stand.append(document.createElement("span"))
          stands.append(stand)
        }
        document.body.append(stands)
      }, strips)
      const measure = (height, offsetTop = 0, scale = 1) => tab.evaluate(async ({values, strips}) => {
        const root = document.documentElement
        for (const [key, value] of Object.entries(values))
          Object.defineProperty(visualViewport, key, {configurable: true, value})
        visualViewport.dispatchEvent(new Event("resize"))
        visualViewport.dispatchEvent(new Event("scroll"))
        await new Promise(requestAnimationFrame)
        const box = id => document.getElementById(id).getBoundingClientRect()
        const field = document.getElementById("composer-input")
        const main = document.getElementById("main")
        return {
          open: root.hasAttribute("data-keyboard-open"),
          writing: root.hasAttribute("data-composer-focus"),
          top: getComputedStyle(document.getElementById("thread-top")).display,
          vars: ["--o-vv-h", "--o-vv-top", "--o-kb-h"].map(name => root.style.getPropertyValue(name)),
          shell: box("shell").toJSON(), style: document.getElementById("shell").getAttribute("style"),
          header: box("thread-header").top, bottom: box("composer-dock").bottom,
          room: box("composer-dock").top - box("thread-top").bottom,
          history: document.querySelectorAll("[data-history]:not(#rail-history *)").length, scroll: window.scrollY,
          overflow: Math.max(root.scrollWidth - root.clientWidth, main.scrollWidth - main.clientWidth),
          field: box("composer-input").height,
          lines: (field.clientHeight - parseFloat(getComputedStyle(field).paddingTop) * 2) /
            parseFloat(getComputedStyle(field).lineHeight),
          quota: box("composer-quota-slot").height,
          caret: field === document.activeElement && field.selectionEnd === field.value.length &&
            field.scrollHeight - field.scrollTop <= field.clientHeight + 1,
          aside: strips.map(id => {
            const strip = document.getElementById(id)
            return strip ? getComputedStyle(strip).display === "none" : null
          })
        }
      }, {values: {height, offsetTop, scale}, strips})

      // The page gets lower and as tall as before again, before the browser tells of the scroll in
      // between. That is no scroll of theirs, so the thread stays at its end.
      const left = await tab.evaluate(async () => {
        const main = document.getElementById("main"), frame = () => new Promise(requestAnimationFrame)
        // After the callbacks of a frame, and before the scroll event that the next one brings.
        const after = () => new Promise(resolve => {
          const {port1, port2} = new MessageChannel()
          port1.onmessage = resolve
          requestAnimationFrame(() => port2.postMessage(0))
        })
        const gap = () => main.scrollHeight - main.clientHeight - main.scrollTop
        const filler = document.createElement("div")
        filler.style.height = "90px"
        document.getElementById("thread-col").append(filler)
        for (let n = 0; n < 60 && gap() > 1; n++) await frame()
        await new Promise(resolve => setTimeout(resolve, 300))
        const from = main.scrollTop
        main.style.maxHeight = main.clientHeight - 300 + "px"
        filler.style.display = "none"
        for (let n = 0; n < 60 && main.scrollTop <= from; n++) await after()
        const low = main.scrollTop
        main.style.maxHeight = ""
        const pulled = main.scrollTop
        filler.style.display = ""
        for (let n = 0; n < 60 && gap() > 1; n++) await frame()
        const end = Math.round(gap())
        filler.remove()
        for (let n = 0; n < 60 && gap() > 1; n++) await frame()
        return {from, low, pulled, end}
      })
      check(left.low > left.from && left.pulled < left.low, "The page did not get lower", left)
      check(left.end <= 1, "The thread left its end with the page's height", left)
      const before = await measure(844)
      const unchanged = state => check(!state.open && !state.writing && state.vars.every(v => !v) &&
        state.style === before.style && JSON.stringify(state.shell) === JSON.stringify(before.shell) &&
        JSON.stringify(state.aside) === JSON.stringify(before.aside),
        "Shell changed at rest", state)
      const aside = (state, where) => check(state.aside.every(Boolean), "A strip stayed while typing " + where, state)
      check(before.shell.height === 844 && !before.style, "Unexpected resting shell", before)
      if (phone) {
        await input.blur()
        unchanged(await measure(460, 54))
        await input.focus()
      }
      unchanged(await measure(460, 54, 2))
      if (phone) {
        unchanged(await measure(724))
        await tab.setViewportSize({width, height: 460})
        const resized = await measure(460)
        check(resized.open && resized.shell.top === 0 && resized.shell.height === 460 &&
          resized.bottom === 460, "Layout resize applied twice", resized)
        await tab.setViewportSize({width, height: 844})
        unchanged(await measure(844))
      }

      for (const height of [650, 492, 460]) {
        const state = await measure(height, 54)
        if (!phone) unchanged(state)
        else aside(state, "on the phone")
        if (phone) check(state.open && !state.history && !state.scroll &&
          Math.abs(state.header - 54) <= 1 && Math.abs(state.bottom - 54 - height) <= 2 &&
          state.vars.join() === [height + "px", "54px", (844 - height) + "px"].join(),
          "Shell missed visible viewport", state)
      }
      await tab.keyboard.insertText(Array.from({length: 20}, (_, i) => "Line " + (i + 1)).join("\n"))
      if (phone) {
        for (const pan of [54, 110, 175, 240, 280]) {
          const panned = await measure(460, pan)
          check(panned.open && panned.header === pan && panned.bottom === pan + 460,
            "Keyboard lost during Safari pan", panned)
        }
        const gauge = tab.locator("#composer-quota")
        for (const level of ["ahead", "near", "used_up"]) {
          await gauge.evaluate((el, level) => el.dataset.level = level, level)
          const state = await measure(460, 54)
          check(!!state.quota === (level !== "ahead"), "Wrong typing quota visibility", state)
        }
      }
      const typed = await measure(460, 54)
      check(!typed.overflow && !typed.scroll && typed.caret && typed.room >= 120 &&
        (!phone || typed.field <= 138 && Number.isInteger(typed.lines)), "Long draft obscures conversation or caret", typed)
      for (const choice of ["light", "dark"]) {
        await tab.evaluate(choice => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice}})), choice)
        check(await themeMatches(), "Theme color mismatch", choice)
        await tab.screenshot({animations: "disabled", path: proof + "/" + width + "-" + choice + ".png",
          clip: {x: 0, y: phone ? 54 : 0, width, height: phone ? 460 : 844}})
      }
      unchanged(await measure(844))
      if (phone) {
        await tab.setViewportSize({width: 844, height: 390})
        await measure(390)
        const landscape = await measure(240)
        check(landscape.open && !landscape.history && landscape.lines === 3 &&
          landscape.shell.height === 240 && !landscape.overflow,
          "A long draft does not show three lines in landscape", landscape)
        aside(landscape, "in landscape")
        check(landscape.writing && landscape.top === "none", "The header stays over the message field in landscape", landscape)
        // In another field of the page the header stays.
        await tab.evaluate(() => {
          const other = document.createElement("input")
          other.id = "other-field"
          document.getElementById("composer-dock").append(other)
          other.focus()
        })
        const other = await measure(240)
        check(other.open && !other.writing && other.top !== "none", "The header went for another field", other)
        await input.focus()
        await tab.evaluate(() => document.getElementById("other-field").remove())
        await tab.setViewportSize({width, height: 844})
        unchanged(await measure(844))
        await input.fill("")
        // Check each state in isolation, including the time before a chip renders.
        const navigations = []
        tab.on("request", request => {
          if (request.isNavigationRequest() && request.frame() === tab.mainFrame()) navigations.push(request.url())
        })
        const original = await tab.evaluateHandle(() => document)
        for (const state of ["data-draft-image", "data-chip", "data-uploading-image", "data-uploading-file",
          "preparingImages", "allow_files", "validation", "activeRefs"]) {
          await tab.evaluate(async state => {
            const form = document.getElementById("composer")
            const hook = window.liveSocket.main.getHook(form)
            const upload = document.querySelector("#composer-image-upload input[type=file]")
            const entry = document.createElement("span")
            if (state === "preparingImages") hook.preparingImages = 1
            else if (state === "allow_files") form.classList.add("phx-hook-loading")
            else if (state === "validation") upload.classList.add("phx-change-loading")
            else if (state === "activeRefs") upload.dataset.phxActiveRefs = "0"
            else {
              entry.setAttribute(state, "")
              form.append(entry)
            }
            window.dispatchEvent(new CustomEvent("phx:static:changed"))
            await new Promise(requestAnimationFrame)
            entry.remove()
            hook.preparingImages = 0
            form.classList.remove("phx-hook-loading")
            upload.classList.remove("phx-change-loading")
            upload.dataset.phxActiveRefs = ""
          }, state)
          check(!navigations.length && await original.evaluate(doc => doc === document), "Reload during " + state, navigations)
        }
        // Saved chips can be the only evidence before chip-restore returns.
        await tab.evaluate(async () => {
          const key = "ontic:chips:" + document.getElementById("composer").dataset.thread
          localStorage.setItem(key, JSON.stringify([{kind: "file"}]))
          window.dispatchEvent(new CustomEvent("phx:static:changed"))
          await new Promise(requestAnimationFrame)
          localStorage.removeItem(key)
        })
        check(!navigations.length && await original.evaluate(doc => doc === document),
          "Reload before chip restore", navigations)

        // Trigger a channel error. LiveView removes the local marker on rejoin.
        for (const marker of ["data-draft-image", "data-uploading-file"]) {
          await tab.evaluate(marker => {
            const entry = document.createElement("span")
            entry.setAttribute(marker, "")
            document.getElementById("composer").append(entry)
            window.liveSocket.main.channel.trigger("phx_error", {})
          }, marker)
          await tab.locator("#composer [" + marker + "]").waitFor({state: "detached", timeout: 45000})
          await tab.locator(".phx-connected #composer").waitFor({timeout: 45000})
          await tab.evaluate(async () => {
            window.dispatchEvent(new CustomEvent("phx:static:changed"))
            window.dispatchEvent(new CustomEvent("phx:navigate", {detail: {href: location.href}}))
            await new Promise(requestAnimationFrame)
          })
          check(!navigations.length && await original.evaluate(doc => doc === document),
            "Reload after reconnect with " + marker, navigations)
          await tab.evaluate(() => {
            const {draft} = window.liveSocket.main.getHook(document.getElementById("composer"))
            window.dispatchEvent(new CustomEvent("phx:composer:sent", {detail: {message_id: draft.id}}))
          })
        }
        await original.dispose()
        await Promise.all([
          tab.waitForEvent("load", {timeout: 45000}),
          tab.evaluate(() => window.dispatchEvent(new CustomEvent("phx:navigate", {detail: {href: location.href}})))
        ])
      }
      const url = new URL(page.url())
      url.searchParams.set("vv_debug", "1")
      await tab.goto(url.href)
      await tab.locator(".phx-connected #composer-input").waitFor()
      await input.focus()
      const debug = await measure(460, 54)
      const nodes = tab.locator("[data-vv-debug]")
      const pill = nodes.first()
      check(await nodes.count() === 3 && await pill.isVisible() &&
        (await pill.innerText()).includes("vv.h 460 vv.top 54") &&
        (await pill.innerText()).includes("dock " + Math.round(debug.bottom)),
        "Missing viewport diagnostics or stale geometry", debug)
      for (const choice of ["light", "dark"]) {
        await tab.evaluate(choice => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice}})), choice)
        await tab.screenshot({animations: "disabled", path: proof + "/" + width + "-" + choice + "-debug.png"})
      }
      results.push({width, typed})
    } finally {
      await context.close()
    }
  }
  return results
}
