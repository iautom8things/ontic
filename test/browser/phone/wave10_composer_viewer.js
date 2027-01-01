// The phone runner supplies a signed-in thread with tickets and repeated checkpoints.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const storageState = await page.context().storageState()
  for (const width of [390, 1440]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390
    const viewport = {width, height: 844}
    const tab = await page.context().browser().newPage({storageState, viewport, screen: viewport,
      hasTouch: phone, isMobile: phone, colorScheme, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    let cancelledPreflight = false
    tab.on("websocket", socket => socket.on("framesent", ({payload}) => {
      if (typeof payload === "string" && payload.includes('"allow_upload"') && payload.includes("Cancelled.svg"))
        cancelledPreflight = true
    }))
    const el = sel => tab.locator(sel)
    const tap = item => phone ? item.tap() : item.click()
    const shot = name => tab.screenshot({path: proof + "/wave10-" + name + "-" + width + "-" + colorScheme + ".png"})
    const check = (ok, why, data) => {
      if (!ok) throw Error([width, colorScheme, why, JSON.stringify(data)].join(" "))
    }
    try {
      await tab.goto(new URL("/chat/chief-of-staff", page.url()).href)
      const ring = el(".phx-connected #thread-mark [data-ring=waiting]")
      await ring.waitFor()
      const mark = await ring.boundingBox()
      const title = await el("#thread-title").boundingBox()
      check(title.x - mark.x - mark.width >= 3, "Waiting ring touches title", {mark, title})
      await shot("waiting")
      await tab.goto(page.url())
      await el(".phx-connected #entries [data-ticket]").last().waitFor()
      await tap(el("#thread-more-toggle"))
      const more = el("#thread-more[data-state=open]")
      await more.waitFor()
      const edges = await more.evaluate(menu => {
        const range = document.createRange()
        const button = menu.querySelector("#turn-index-toggle")
        range.selectNodeContents(button.lastChild)
        return [menu.querySelector("label[for=more-permission-switch]").getBoundingClientRect().left,
          range.getBoundingClientRect().left, menu.scrollWidth - menu.clientWidth]
      })
      check(Math.abs(edges[0] - edges[1]) <= 1 && !edges[2], "More alignment", edges)
      await shot("more")
      await tap(el("#thread-find-toggle"))
      await el("#thread-find-input").fill("Checkpoint")
      await tab.waitForFunction(() => CSS.highlights.get("thread-find")?.size)
      check(!await el("#entries [data-entry].o-reveal").count(), "Find framed the whole row")
      await shot("find")
      await tap(el("#thread-find-close"))
      await tap(el("#entries button[data-ticket]").last())
      const drawer = el("#ticket-drawer")
      await drawer.waitFor()
      if (phone) {
        await drawer.evaluate(e => Promise.all(e.getAnimations().map(a => a.finished)))
        const grab = await drawer.locator("[data-sheet-grab]").boundingBox()
        await tab.mouse.move(180, grab.y + 20)
        await tab.mouse.down()
        await tab.mouse.move(180, 35, {steps: 8})
        await tab.mouse.up()
        await tab.waitForFunction(() => document.querySelector("#ticket-drawer").clientHeight > 700)
        const top = (await drawer.boundingBox()).y
        const header = await el("#thread-header").boundingBox()
        check(top >= header.y + header.height, "Ticket covers header", {top, header})
      }
      await shot("ticket")
      await tap(el("#ticket-drawer-close"))
      await drawer.waitFor({state: "hidden"})
      const input = el("#composer-input")
      await input.fill("Draft line\n".repeat(30))
      for (const kind of ["model", "effort"]) {
        const trigger = el("#composer-" + kind + "-picker-button")
        const panel = el("#composer-" + kind + (phone ? "-sheet" : "-picker-menu"))
        for (const task of ["pick", "dismiss", "reading"]) {
          await input.evaluate((field, task) => {
            if (task === "reading") field.blur()
            else field.focus()
            field.setSelectionRange(57, task === "dismiss" ? 61 : 57)
            field.scrollTop = 40
          }, task)
          await tap(trigger)
          await panel.waitFor()
          check(await panel.evaluate(p => p.scrollWidth <= p.clientWidth), "Picker overflow")
          if (task === "pick") await shot(kind + "-picker")
          await input.evaluate(field => { field.setSelectionRange(0, 0); field.scrollTop = 0 })
          if (task === "pick") {
            const row = phone ? (kind === "model" ? "#composer-current-models button" : "#composer-effort-levels button") :
              '[role=menuitemradio]'
            await tap(panel.locator(row + ":visible").first())
          } else if (phone) await tab.touchscreen.tap(10, 100)
          else await el("#thread-header").click({position: {x: 2, y: 2}})
          await panel.waitFor({state: "hidden"})
          const caret = await input.evaluate(f => [document.activeElement === f, f.selectionStart, f.selectionEnd, f.scrollTop])
          check(task === "reading" ? !caret[0] : caret.join() === (task === "pick" ? "true,57,57,40" : "true,57,61,40"),
            kind + " " + task, caret)
          if (task === "pick") await shot("caret-after-pick" + (kind === "model" ? "" : "-effort"))
        }
      }
      if (!phone) {
        await input.evaluate(field => {
          field.focus()
          field.setSelectionRange(57, 61)
          field.scrollTop = 40
        })
        await el("#composer-model-picker-button").click()
        await el("#composer-model-picker-menu").waitFor()
        await el("#composer-effort-picker-button").click()
        const effort = el("#composer-effort-picker-menu")
        await effort.waitFor()
        await input.evaluate(field => { field.setSelectionRange(0, 0); field.scrollTop = 0 })
        await effort.locator('[role=menuitemradio]:visible').first().click()
        await effort.waitFor({state: "hidden"})
        const caret = await input.evaluate(f => [document.activeElement === f, f.selectionStart, f.selectionEnd, f.scrollTop])
        check(caret.join() === "true,57,61,40", "Model to Effort", caret)
      }
      await input.fill("")
      await input.blur()
      // Hold decoding across removal and a live patch that reuses the composer.
      const pending = await tab.evaluate(async () => {
        const form = document.querySelector("#composer")
        const hook = window.liveSocket.main.getHook(form)
        const {thread, running} = form.dataset
        const {prepareImage, upload} = hook
        const file = new File(["held"], "Held.png", {type: "image/png"})
        let release, uploads = 0
        hook.prepareImage = () => new Promise(resolve => { release = () => resolve(file) })
        hook.upload = () => uploads++
        const removed = hook.addImages([file])
        form.querySelector("#composer-preparing button").click()
        const unblocked = !hook.sendButton.disabled
        release()
        await removed
        const abandoned = hook.addImages([file])
        form.dataset.thread = thread + "-next"
        form.dataset.running = "true"
        hook.updated()
        const stop = form.querySelector("#composer-stop").getClientRects().length > 0
        hook.input.value = "Next message"
        hook.syncButtons()
        const send = !hook.sendButton.disabled && hook.sendButton.getClientRects().length > 0
        hook.input.value = ""
        Object.assign(form.dataset, {thread, running})
        hook.updated()
        release()
        await abandoned
        Object.assign(hook, {prepareImage, upload})
        return {unblocked, stop, send, uploads, slots: form.querySelectorAll("#composer-preparing li").length}
      })
      check(pending.unblocked && !pending.uploads && !pending.slots, "Removed during decode", pending)
      check(pending.stop && pending.send, "Thread switch during decode", pending)
      // Remove after dispatch, before the first patch replaces the local slot.
      await tab.evaluate(async () => {
        const hook = window.liveSocket.main.getHook(document.querySelector("#composer"))
        await hook.addImages([new File(["<svg/>"], "Cancelled.svg", {type: "image/svg+xml"})])
        hook.el.querySelector("#composer-preparing button").click()
        await new Promise(resolve => hook.pushEvent("allow_files", {}, resolve))
      })
      await el("#composer[data-uploading=false]").waitFor()
      check(!cancelledPreflight && !await el("#composer-shelf li").count(), "Upload reappeared after cancellation")
      await tab.evaluate(async () => {
        const hook = window.liveSocket.main.getHook(document.querySelector("#composer"))
        hook.pushEvent("chip-add", {kind: "quote", label: "You", by: "owner", body: "Next steps"})
        const files = [new File(["Sketch notes"], "Notes.txt", {type: "text/plain"})]
        const canvas = document.createElement("canvas")
        canvas.width = 1080
        canvas.height = 780
        const ctx = canvas.getContext("2d")
        for (let i = 0; i < 6; i++) {
          ctx.fillStyle = "hsl(" + (172 + i * 19) + ",50%,30%)"
          ctx.fillRect(0, 0, canvas.width, canvas.height)
          ctx.fillStyle = "white"
          ctx.font = "48px sans-serif"
          for (let y = 0; y < 6; y++) for (let x = 0; x < 8; x++)
            ctx.fillText(String.fromCharCode(65 + x) + (y + 1), x * 135 + 28, y * 130 + 78)
          const blob = await new Promise(resolve => canvas.toBlob(resolve))
          files.push(new File([blob], "Map " + (i + 1) + ".png", {type: blob.type}))
        }
        window.files = files
      })
      await el("[data-chip=quote]").waitFor()
      await tab.evaluate(() => {
        const hook = window.liveSocket.main.getHook(document.querySelector("#composer"))
        hook.addImages([window.files.shift()])
      })
      await el("[data-chip=file]").waitFor()
      await tab.evaluate(() => {
        const hook = window.liveSocket.main.getHook(document.querySelector("#composer"))
        const gate = new Promise(resolve => window.release = resolve)
        const prepare = hook.prepareImage.bind(hook)
        hook.prepareImage = async file => { await gate; return prepare(file) }
        hook.addImages(window.files)
      })
      const shelf = el("#composer-shelf")
      const boxes = () => shelf.evaluate(s => {
        const slots = [...s.querySelectorAll("li")]
        return {height: s.clientHeight, sizes: slots.map(n => [n.offsetWidth, n.offsetHeight, n.offsetTop]),
          overflow: [document.documentElement, document.querySelector("#main"), document.querySelector("#composer")]
            .some(n => n.scrollWidth > n.clientWidth), scroll: s.scrollWidth > s.clientWidth}
      })
      const before = await boxes()
      check(before.sizes.length === 8 && new Set(before.sizes.map(String)).size === 1 &&
        !before.overflow && before.scroll, "Preparing", before)
      await shot("shelf-preparing")
      // Pause binary chunks after LiveView has accepted the files and drawn progress.
      await tab.evaluate(() => {
        const send = WebSocket.prototype.send
        const chunks = []
        WebSocket.prototype.send = function(data) {
          if (typeof data === "string") return send.call(this, data)
          chunks.push(() => send.call(this, data))
        }
        window.resumeUpload = () => {
          WebSocket.prototype.send = send
          chunks.forEach(sendChunk => sendChunk())
        }
        window.release()
      })
      await el("[data-uploading-image] progress").nth(5).waitFor()
      const uploading = await boxes()
      check(uploading.sizes.length === 8 && uploading.height === before.height &&
        !uploading.overflow && uploading.sizes.every(b => b[0] === before.sizes[0][0] &&
          b[1] === before.sizes[0][1]), "Upload slots", uploading)
      await shot("shelf-uploading")
      await tab.evaluate(() => window.resumeUpload())
      await el("[data-draft-image]").nth(5).waitFor()
      await el("[data-chip=file]").waitFor()
      await el("#composer[data-uploading=false]").waitFor()
      const after = await boxes()
      check(Math.abs(before.height - after.height) <= 1 && !after.overflow &&
        before.sizes.map(b => b.slice(0,2)).join() === after.sizes.map(b => b.slice(0,2)).join(), "Ready", after)
      await shot("shelf-ready")
      await tab.evaluate(() => window.liveSocket.main.getHook(document.querySelector("#composer"))
        .addImages([new File(["broken"], "Broken.png", {type: "image/png"})]))
      // A picture the browser cannot decode attaches as the file it is.
      const original = el("[data-chip=file]").filter({hasText: "Broken.png"})
      await original.waitFor()
      const undecoded = await boxes()
      check(undecoded.height === before.height && !undecoded.overflow && !await el("#composer-shelf [role=alert]").count(),
        "Undecoded picture", undecoded)
      await shot("shelf-original")
      await tap(original.getByRole("button", {name: "Remove Broken.png"}))
      await original.waitFor({state: "detached"})
      await tap(el("[data-draft-image] button[aria-haspopup=dialog]").first())
      const viewer = el('[id^=lightbox-][data-state=open]')
      const pan = viewer.locator('[id$="-pan"]')
      const img = pan.locator("img")
      await img.evaluate(i => i.decode())
      const close = viewer.getByRole("button", {name: "Close image"})
      const checkUncovered = async button => {
        if (phone) return
        // A center click can still pass when the header covers the top of a button.
        const visible = await button.evaluate(b => {
          const {left, top, width, height} = b.getBoundingClientRect()
          return [top + 1, top + height / 2, top + height - 1].every(y =>
            b.contains(document.elementFromPoint(left + width / 2, y)))
        })
        check(visible, "Viewer control covered", await button.getAttribute("id"))
      }
      await checkUncovered(close)
      await shot("viewer-fit")
      const fit = await img.boundingBox()
      const double = async (x, y) => {
        if (phone) { await tab.touchscreen.tap(x, y); await tab.touchscreen.tap(x, y) }
        else await tab.mouse.dblclick(x, y)
      }
      const x = Math.round(fit.x + fit.width * 0.61), y = Math.round(fit.y + fit.height * 0.4)
      await double(x, y)
      const reset = viewer.getByRole("button", {name: "Reset"})
      await reset.waitFor()
      const zoom = await img.boundingBox(), frame = await pan.boundingBox()
      check(zoom.width > fit.width && ["x", "y"].every(axis => {
        const length = axis === "x" ? "width" : "height"
        const fraction = ((axis === "x" ? x : y) - fit[axis]) / fit[length]
        return Math.abs(zoom[axis] + fraction * zoom[length] - frame[axis] - frame[length] / 2) <= 8
      }), "Zoom center", {fit, frame, zoom})
      await checkUncovered(reset)
      await checkUncovered(close)
      await shot("viewer-zoomed")
      check(await pan.evaluate(p => {
        p.scrollTo(1e6, 1e6)
        const end = p.scrollTop > 0 && p.scrollLeft > 0 && p.scrollTop + p.clientHeight === p.scrollHeight &&
          p.scrollLeft + p.clientWidth === p.scrollWidth
        p.scrollTo(-100, -100)
        return end && !p.scrollTop && !p.scrollLeft
      }), "Pan bounds")
      await double(x, y)
      await reset.waitFor({state: "hidden"})
      await double(x, y)
      await tap(reset)
      check(Math.abs((await img.boundingBox()).width - fit.width) <= 1, "Reset")
      await tap(close)
    } finally {
      await tab.close()
    }
  }
}
