// playwright-cli run-code on a signed-in, fresh triage-pm lane. Only send and stop are intercepted.
// Set window.__onticProofDir on the signed-in page to an existing screenshot directory.
async page => {
  const url = await page.evaluate(() => location.origin + "/chat/triage-pm")
  const proof = await page.evaluate(() => window.__onticProofDir)
  const storageState = await page.context().storageState()
  const check = (ok, what) => { if (!ok) throw Error(what) }
  for (const width of [390, 1440]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390
    const viewport = {width, height: phone ? 844 : 900}
    const tab = await page.context().browser().newPage({storageState, viewport, screen: viewport,
      hasTouch: phone, isMobile: phone, colorScheme})
    tab.setDefaultTimeout(15000)
    const input = tab.locator("#composer-input")
    const send = tab.locator("#composer-send")
    const stop = tab.locator("#composer-stop")
    const chip = tab.locator("#composer-recovery")
    const photo = tab.locator("[data-draft-image]")
    const shoot = async name => {
      check(await tab.evaluate(() => ["#main", "#composer"].every(sel => {
        const el = document.querySelector(sel)
        return el.scrollWidth <= el.clientWidth
      })), name + " overflow")
      if (proof) await tab.screenshot({path: proof + "/" + name + "-" + width + "-" + colorScheme + ".png"})
    }
    const tap = button => phone ? button.tap() : button.click()
    const attach = async pdf => {
      await tab.evaluate(pdf => {
        const canvas = document.createElement("canvas")
        const ctx = canvas.getContext("2d")
        ctx.fillStyle = "teal"
        ctx.fillRect(0, 0, canvas.width, canvas.height)
        const file = pdf ? new File(["%PDF-1.7\n%%EOF\n"], "Notes.pdf", {type: "application/pdf"}) :
          new File([Uint8Array.from(atob(canvas.toDataURL().split(",")[1]), c => c.charCodeAt(0))],
            "Lake.png", {type: "image/png"})
        const preparing = () => document.querySelector("#composer[data-uploading=true] #composer-send:disabled")
        window.hook.addImages([file])
        if (!preparing()) throw Error("Send enabled during preparation")
        if (pdf) return
        // A drop cuts the picture off and says so. Added again, it attaches.
        window.hook.disconnected()
        window.hook.reconnected()
        if (preparing() || !document.querySelector("#composer").innerText.includes("Add it again"))
          throw Error("A drop kept a picture that was on its way")
        window.hook.addImages([file])
        if (!preparing()) throw Error("Send enabled during preparation")
      }, pdf)
      await tab.locator(pdf ? "[data-chip=file]" : "[data-draft-image]").waitFor()
      await tab.locator("#composer[data-uploading=false]").waitFor()
    }
    const ack = () => tab.evaluate(() => window.ack())
    const sentOnce = async () => check(await tab.evaluate(() => {
      const sends = window.sends.splice(0)
      return sends.length === 1 && !window.stops && window.events.splice(0).join() === sends[0].message_id
    }), "Expected one matching send event and no stops")
    try {
      await tab.goto(url)
      await tab.locator(".phx-connected #composer").waitFor()
      await tab.evaluate(() => {
        const form = document.querySelector("#composer")
        const hook = window.hook = window.liveSocket.main.getHook(form)
        hook.js().ignoreAttributes(form, ["data-running"])
        form.dataset.running = "true"
        hook.updated()
        window.sends = []
        window.events = []
        window.stops = 0
        document.querySelector("#main").addEventListener("thread:send", e => window.events.push(e.detail.message_id))
        form.querySelector("#composer-stop").addEventListener("click", e => {
          e.stopImmediatePropagation()
          window.stops++
        })
        const push = hook.pushEvent.bind(hook)
        hook.pushEvent = (name, payload, reply) => {
          if (name !== "send") return push(name, payload, reply)
          window.sends.push(payload)
          window.reply = reply
          window.ack = () => window.dispatchEvent(new CustomEvent("phx:composer:sent", {detail: payload}))
        }
        window.cancelDraft = text => window.dispatchEvent(new CustomEvent("phx:composer:restore",
          {detail: {thread: hook.thread, text}}))
      })
      await input.fill("   ")
      check(await stop.isVisible() && !await send.isVisible(), "Whitespace must show Stop")
      await input.fill("")
      for (const kind of ["photo", "file", "quote"]) {
        if (kind === "quote") await tab.evaluate(() => window.hook.pushEvent("chip-add",
          {kind: "quote", label: "You", by: "owner", body: "Next steps"}))
        else await attach(kind === "file")
        const item = kind === "photo" ? photo : tab.locator("[data-chip=" + kind + "]")
        await item.waitFor()
        check(await send.isVisible() && !await stop.isVisible(), kind + " hides Send")
        if (kind === "photo") {
          await photo.locator("button[aria-haspopup=dialog] img").evaluate(img => img.decode())
          await shoot("photo")
        }
        if (kind === "file") await input.fill("See notes")
        await tap(send)
        await sentOnce()
        // The send shows at once with a preview of its attachment, which the server owns until composer:sent.
        const bubble = tab.locator("#thread-pending > *")
        const preview = bubble.locator("[data-pending-attachments] > *")
        const name = {photo: "Lake.png", file: "Notes.pdf", quote: "Next steps"}[kind]
        check(await item.isVisible() && await bubble.count() === 1 && await preview.count() === 1 &&
          (await preview.innerText()).includes(name) && (kind !== "photo" || await preview.locator("img").count() === 1),
          "Attachment cleared")
        if (kind === "file") {
          await tab.evaluate(() => {
            const error = document.createElement("p")
            error.id = "composer-error"
            window.hook.el.append(error)
            window.reply()
            error.remove()
          })
          check(await item.isVisible() && !await bubble.count() && (await chip.innerText()).includes("Not sent"),
            "Refusal lost the attachment")
          await tap(tab.locator("#composer-restore"))
          check(await input.inputValue() === "See notes", "Refusal lost the caption")
          await input.fill("")
        } else {
          await ack()
          check(await item.isVisible() && !await bubble.count(), "Bubble outlived acknowledgment")
        }
        await item.getByRole("button", {name: /^Remove/}).click()
        await item.waitFor({state: "detached"})
      }
      const ensureSlot = () => tab.evaluate(() => {
        // Before Wave 3, LiveView removes this test slot when uploads patch the page.
        if (!document.querySelector("#thread-pending")) {
          const slot = document.createElement("div")
          slot.id = "thread-pending"
          slot.setAttribute("phx-update", "ignore")
          document.querySelector("#entries").after(slot)
        }
      })
      await ensureSlot()
      await tab.evaluate(() => {
        const old = document.createElement("div")
        old.id = "entry-you-old"
        old.innerHTML = '<div data-entry="you"><p data-bubble>Delayed</p></div>'
        document.querySelector("#entries").append(old)
      })
      for (const replaced of [false, true]) for (const edited of [false, true]) {
        await input.fill("Delayed")
        await tap(send)
        await tab.evaluate(async ({edited, replaced}) => {
          const {hook, sends: [{message_id}]} = window
          const other = document.createElement("input")
          document.body.append(other)
          other.focus()
          hook.finish(message_id, true)
          if (other !== document.activeElement || hook.input.value !== "Delayed")
            throw Error("Recovery stole focus or lost text")
          if (edited) {
            hook.input.value += " edit"
            hook.input.dispatchEvent(new Event("input", {bubbles: true}))
          }
          const row = document.createElement("div")
          row.id = "entry-you-s-" + (replaced ? "server-" : "") + message_id
          row.innerHTML = '<div data-entry="you"><p data-bubble>Delayed</p></div>'
          row.dataset.provisional = "true"
          document.querySelector("#entries").append(row)
          await Promise.resolve()
          if (!hook.input.value) throw Error("Provisional row cleared recovery")
          delete row.dataset.provisional
          await Promise.resolve()
          if (hook.input.value !== (edited ? "Delayed edit" : "") || other !== document.activeElement)
            throw Error("History did not reconcile the active draft safely")
          row.remove()
          other.remove()
        }, {edited, replaced})
        await sentOnce()
      }
      await tab.evaluate(() => document.querySelector("#entry-you-old")?.remove())
      await input.fill("Peer draft")
      await tap(send)
      await tab.evaluate(async () => {
        const {hook, sends: [{message_id}]} = window
        const row = document.createElement("div")
        row.id = "entry-you-" + message_id
        row.dataset.provisional = "true"
        document.querySelector("#entries").append(row)
        await Promise.resolve()
        if (document.querySelector("#thread-pending > *")) throw Error("Duplicate peer echo")
        row.remove()
        window.dispatchEvent(new CustomEvent("phx:composer:refused", {detail: {message_id}}))
        if (hook.input.value !== "Peer draft") throw Error("Peer refusal lost the draft")
      })
      await sentOnce()
      for (const delivery of ["away", "returned", "history"]) {
        await input.fill("Saved " + delivery)
        await tap(send)
        await tab.evaluate(async delivery => {
          const {hook, sends: [{message_id}]} = window
          const thread = hook.thread
          const key = hook.key() + ":restore"
          const visit = slug => {
            hook.el.dataset.thread = slug
            hook.updated()
          }
          const accepted = () => window.dispatchEvent(new CustomEvent("phx:draft:sent",
            {detail: {thread, message_id}}))
          visit("other-thread")
          if (delivery === "away") accepted()
          visit(thread)
          if (delivery !== "away" && hook.recovery.hidden) throw Error("Missing saved Restore")
          if (delivery === "returned") accepted()
          if (delivery === "history") {
            const row = document.createElement("div")
            row.id = "entry-you-s-" + message_id
            document.querySelector("#entries").append(row)
            await Promise.resolve()
            row.remove()
          }
          if (!hook.recovery.hidden || sessionStorage.getItem(key)) throw Error("Stale Restore on " + delivery)
        }, delivery)
        await sentOnce()
      }
      await input.fill("Can we try this on Friday?")
      const point = await send.boundingBox()
      const x = point.x + point.width / 2
      const y = point.y + point.height / 2
      const press = () => phone ? tab.touchscreen.tap(x, y) : tab.mouse.click(x, y)
      await press()
      const tapped = Date.now()
      await tab.evaluate(async () => {
        setTimeout(() => {
          const real = document.createElement("div")
          real.id = "entry-you-" + window.events[0]
          const pending = document.querySelector("#thread-pending > *")
          const top = pending.getBoundingClientRect().top
          const message = document.querySelector("#entries [data-entry=you]")?.cloneNode(true)
          if (!message) throw Error("Seed a prompt to measure the swap")
          message.querySelector("[data-bubble]").textContent = pending.querySelector("p").textContent
          real.append(message)
          document.querySelector("#entries").append(real)
          window.ack()
          window.double = !!document.querySelector("#thread-pending > *")
          requestAnimationFrame(() => requestAnimationFrame(() => {
            window.drift = Math.abs(top - real.getBoundingClientRect().top)
            real.remove()
          }))
        }, 800)
        await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve())))
        if (document.activeElement !== window.hook.input || window.hook.input.value ||
            !document.querySelector("#thread-pending .hero-hourglass-micro") ||
            document.querySelector("#thread-pending p").textContent !== "Can we try this on Friday?")
          throw Error("Pending bubble or focused empty field missing after two frames")
      })
      await tab.waitForTimeout(Math.max(0, 150 - (Date.now() - tapped)))
      check(await stop.isVisible(), "Stop did not replace Send")
      await press()
      await shoot("pending")
      await tab.waitForFunction(() => window.drift !== undefined)
      const drift = await tab.evaluate(() => window.drift)
      check(drift <= 2, "Bubble moved " + drift + "px")
      check(!await tab.evaluate(() => window.double), "Two bubbles at acknowledgment")
      await sentOnce()
      check(await stop.isVisible(), "No Stop after acknowledgment")
      await tap(stop)
      check(await tab.evaluate(() => window.stops === 1), "Stop still guarded after 800 ms")
      await tab.evaluate(() => { window.stops = 0 })
      await input.fill("Friday")
      await tap(send)
      await input.fill("Try  instead")
      await tab.evaluate(() => {
        const error = document.createElement("p")
        error.id = "composer-error"
        window.hook.el.append(error)
        window.reply()
        error.remove()
      })
      check(await input.inputValue() === "Try  instead" && (await chip.innerText()).includes("Not sent"), "Lost draft")
      await shoot("restore")
      await input.evaluate(el => el.setSelectionRange(4, 4))
      await tap(tab.locator("#composer-restore"))
      check(await input.inputValue() === "Try Friday instead", "Restore missed caret")
      await sentOnce()
      if (phone) await tab.setViewportSize({width: 460, height: 844})
      await input.fill("Queued")
      await tap(send)
      await ack()
      await input.fill("New")
      await attach(false)
      await tab.evaluate(() => window.cancelDraft("Queued"))
      check(await input.inputValue() === "New" && (await chip.innerText()).includes("Cancelled"), "Cancel lost draft")
      await tap(tab.locator("#composer-restore"))
      check(await photo.isVisible() && await input.inputValue() === "NewQueued", "Cancel lost photo or text")
      await sentOnce()
      await photo.getByRole("button", {name: /^Remove/}).click()
      await photo.waitFor({state: "detached"})
      if (phone && colorScheme === "light") {
        await ensureSlot()
        await input.fill("Offline")
        await tap(send)
        await tab.evaluate(() => window.hook.disconnected())
        const held = tab.locator("#thread-pending > *")
        check(await input.inputValue() === "" && (await held.innerText()).includes("Sends when the connection is back"),
          "Disconnect did not hold the message")
        await tab.evaluate(() => window.hook.reconnected())
        check(await tab.evaluate(() => {
          const [first, again] = window.sends.splice(1)
          return !again && first.again && first.message_id === window.sends[0].message_id
        }), "Reconnect must send the held message again with its id")
        await sentOnce()
        await ack()
        check(!await held.count(), "Held bubble outlived acknowledgment")
        await input.fill("Unanswered")
        await tap(send)
        await tab.waitForFunction(() => window.hook.input.value === "Unanswered")
        await sentOnce()
        await tab.evaluate(() => window.cancelDraft("Discard this"))
        await tap(tab.locator("#composer-dismiss"))
        check(await chip.isHidden() && await input.inputValue() === "Unanswered", "Dismiss changed draft")
        await tab.evaluate(() => document.querySelector("#thread-pending").remove())
        await input.fill("Fallback")
        await tap(send)
        check(await input.inputValue() === "Fallback", "Missing slot cleared the field")
        await ack()
        await sentOnce()
      }
      await input.fill("Line")
      if (phone) {
        await tab.evaluate(() => {
          let blurs = 0
          const field = window.hook.input
          field.addEventListener("blur", () => blurs++)
          const drag = (tag, x, y) => {
            const el = document.createElement(tag)
            document.querySelector("#thread-body").append(el)
            for (const [type, clientX, clientY] of [["touchstart", 0, 0], ["touchmove", x, y]]) {
              const event = new Event(type, {bubbles: true})
              event.touches = [{clientX, clientY}]
              el.dispatchEvent(event)
            }
            el.remove()
          }
          drag("pre", 90, 20)
          drag("pre", 0, 48)
          drag("p", 90, 48)
          if (blurs) throw Error("Dismissed over code or diagonal swipe")
          drag("p", 0, 48)
          if (blurs !== 1) throw Error("Expected one blur")
        })
        await tab.setViewportSize({width: 844, height: 390})
        await input.press("Enter")
      } else await input.press("Shift+Enter")
      check(await input.inputValue() === "Line\n", "Expected newline")
      if (!phone) {
        await input.press("Enter")
        await sentOnce()
        await ack()
      }
    } finally {
      await tab.close()
    }
  }
}
