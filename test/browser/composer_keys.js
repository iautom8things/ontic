// Run with playwright-cli run-code on a signed-in dev lane with a fresh triage-pm thread.
// Covers ontic.web.threads.req.composer_keys_and_draft and ontic.web.threads.req.side_chat.
async page => {
  const url = await page.evaluate(() => location.origin + "/chat/triage-pm")
  const storageState = await page.context().storageState()
  for (const hasTouch of [false, true]) {
    const tab = await page.context().browser().newPage({hasTouch, storageState})
    try {
      tab.setDefaultTimeout(15000)
      await tab.goto(url)
      await tab.locator(".phx-connected #composer-input").waitFor()
      const main = tab.locator("#composer-input")
      const side = tab.locator("#compact-test textarea")

      // Mount the compact hook without opening a harness session via /btw.
      await tab.evaluate(() => {
        const form = document.createElement("form")
        form.id = "compact-test"
        form.innerHTML = '<div data-value=""><textarea></textarea></div><button type="submit"></button>'
        document.body.prepend(form)
        const compact = window.liveSocket.getHookDefinition("OnticWeb.ThreadComponents.CompactComposer")
        compact.mounted.call({...compact, el: form, handleEvent() {}})

        window.sends = []
        window.sentIds = []
        const hook = window.liveSocket.main.getHook(document.querySelector("#composer"))
        hook.pushEvent = (name, payload) => {
          if (name !== "send") return
          window.sends.push(payload.text)
          window.sentIds.push(payload.message_id)
          window.ack = (id = payload.message_id) => {
            window.dispatchEvent(new CustomEvent("phx:composer:sent", {detail: {message_id: id}}))
          }
          window.hasDraft = () => localStorage.getItem(hook.key()) !== null
        }
        form.addEventListener("submit", event => {
          event.preventDefault()
          event.stopImmediatePropagation()
          window.sends.push(form.querySelector("textarea").value)
        })
      })
      for (const field of [side, main]) {
        if (field === main) await side.evaluate(input => input.form.remove())
        for (const width of hasTouch ? [1366, 760, 761, 390] : [1440, 760]) {
          await tab.setViewportSize({width, height: 938})
          // app.js marks data-phone-keys from the resize event, a frame later.
          await tab.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))))
          const phone = hasTouch && width <= 760
          if (await tab.locator("#composer-hint").isVisible() !== (width > 760))
            throw Error("Enter hint at " + width)

          for (const [key, send] of [["Enter", !phone], ["Shift+Enter", false],
                                     ["Meta+Enter", true], ["Control+Enter", true]]) {
            await field.fill("draft")
            await field.press(key)
            const sent = await tab.evaluate(() => window.sends.splice(0))
            if (send ? sent.length !== 1 || sent[0] !== "draft" :
                       sent.length || await field.inputValue() !== "draft\n")
              throw Error(`${field} ${width} touch=${hasTouch} ${key}`)
          }
          for (const ime of [{isComposing: true}, {keyCode: 229}]) {
            await field.dispatchEvent("keydown", {key: "Enter", ctrlKey: true, ...ime})
            if (await tab.evaluate(() => window.sends.length)) throw Error("Sent during composition")
          }
          await field.press("Alt+Enter")
          if (await tab.evaluate(() => window.sends.length)) throw Error("Alt+Enter sent")

          if (field === side) {
            await side.evaluate(input => input.form.querySelector("button").disabled = true)
            await side.press("Control+Enter")
            if (await tab.evaluate(() => window.sends.length)) throw Error("Disabled side chat sent")
            await side.evaluate(input => input.form.querySelector("button").disabled = false)
            continue
          }

          await tab.evaluate(() => {
            window.restore = (thread, text) => window.dispatchEvent(
              new CustomEvent("phx:composer:restore", {detail: {thread, text}}))
            // Every send so far lands, so no pending bubble holds the restore back.
            window.sentIds.splice(0).forEach(id => window.ack(id))
          })
          await main.fill("")
          await tab.evaluate(() => window.restore("other", "wrong thread"))
          if (await main.inputValue()) throw Error("Restored into another thread")
          if (!await tab.evaluate(() => (localStorage.getItem("ontic:draft:other") || "").includes("wrong thread")))
            throw Error("The other thread's draft did not get its words")
          await tab.evaluate(() => { localStorage.removeItem("ontic:draft:other"); sessionStorage.removeItem("ontic:draft:other") })
          await tab.evaluate(() => window.restore("triage-pm", "withdrawn"))
          if (await main.inputValue() !== "withdrawn" || !await tab.evaluate(() => window.hasDraft()))
            throw Error("Cancel did not restore a draft")
          await main.fill("new draft")
          await tab.evaluate(() => window.restore("triage-pm", "another message"))
          if (await main.inputValue() !== "new draft") throw Error("Cancel replaced a newer draft")

          const menu = tab.locator("#slash-menu")
          const highlighted = menu.locator('[aria-selected="true"]').first()
          await main.fill("/bt")
          await highlighted.waitFor()
          await main.press("Enter")
          if (await main.inputValue() !== "/btw " || await tab.evaluate(() => window.sends.length))
            throw Error("Plain Enter did not pick the command")

          await main.fill("/bt")
          await highlighted.waitFor()
          await main.press("Alt+Enter")
          if ((await main.inputValue()).includes("/btw") || await tab.evaluate(() => window.sends.length))
            throw Error("Alt+Enter picked or sent a command")

          for (const key of ["Meta+Enter", "Control+Enter"]) {
            await main.fill("/bt")
            await highlighted.waitFor()
            await main.press(key)
            const sent = await tab.evaluate(() => window.sends.splice(0))
            if (sent.length !== 1 || sent[0] !== "/bt") throw Error("Slash menu intercepted " + key)

            // Plain text, a slash included, waits as a pending bubble, and the
            // field starts a new draft with the menu closed.
            if (await menu.getAttribute("data-state") !== "closed" || await main.inputValue() !== "")
              throw Error("Sent command stayed in the field")
            await tab.evaluate(() => window.ack())

            await main.press("Enter")
            if (await main.inputValue() !== (phone ? "\n" : "") || await tab.evaluate(() => window.sends.length))
              throw Error("Enter picked or sent a stale command")
          }
        }
      }
    } finally {
      await tab.close()
    }
  }
}
