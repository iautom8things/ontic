// Whose a key and a finger are in a terminal (ontic.terminals.page_keys, page_phone): on the desk
// Escape and the letters of the panel go to the program, Search and leaving are the page's. On the
// phone the bar stands over the keyboard, Ctrl holds for one key, a password has its own field, and
// a finger moves the lines, not the tabs or the sheet.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-terminals")
  await page.goto(new URL("/threads", page.url()).href)
  const row = page.locator("#main a[data-thread-row]", {hasText: "Tide tables for March"}).first()
  await row.waitFor()
  const path = await row.getAttribute("href")
  for (const look of ["dark", "light"]) for (const width of [1440, 1280, 390]) {
    await act("terminals-three")
    const phone = width === 390, at = width + "-" + look
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height: phone ? 844 : 900},
      colorScheme: look, hasTouch: phone, isMobile: phone, deviceScaleFactor: phone ? 2 : 1})
    // What goes out to the program, as bytes.
    await context.addInitScript(() => {
      window.sent = []
      const send = WebSocket.prototype.send
      WebSocket.prototype.send = function (data) {
        if (typeof data !== "string" && this.url.includes("/terminal/")) window.sent.push(new TextDecoder().decode(data))
        else if (typeof data === "string" && data.includes('"paste"') && this.url.includes("/terminal/")) window.sent.push(data)
        return send.call(this, data)
      }
    })
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const el = selector => tab.locator(selector)
    const shot = name => tab.screenshot({path: proof + "/keys-" + name + "-" + at + ".png"})
    const sent = async (wanted, what) => {
      await tab.waitForTimeout(150)
      const got = await tab.evaluate(() => window.sent.splice(0).join(""))
      want(got === wanted, what + " sent " + JSON.stringify(got))
    }
    const inTerminal = () => tab.evaluate(() => !!document.activeElement?.closest(".o-terminal"))
    const live = ".o-terminal:not([data-parked])"
    try {
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      if (width < 1440) await el("#workbench-toggle").click()
      await el("#workbench-terminal-list button[data-item]").first().click()
      await el(live + " .xterm-rows").waitFor()
      await tab.waitForTimeout(700)
      if (!phone) {
        want(await inTerminal(), "an opened terminal has no keyboard")
        await el("#terminal-more-button").click()
        await tab.waitForTimeout(300)
        await shot("more")
        await el("#terminal-more-native").click()
        await el("#terminal-native[data-native=ok]").waitFor()
        await shot("opened")
        await el("#terminal-native-dismiss").click()
        await el(live).click()
        await tab.keyboard.type("fjk]1.")
        await sent("fjk]1.", "the panel's letters")
        await tab.keyboard.press("Escape")
        await sent("\x1b", "Escape")
        want(await el("#workbench-terminal").isVisible(), "Escape closed the terminal")
        await tab.keyboard.press("Tab")
        await sent("\t", "Tab")
        for (const [key, byte] of [["Control+k", "\x0b"], ["Control+d", "\x04"], ["Control+c", "\x03"], ["Control+b", "\x02"]]) {
          await tab.keyboard.press(key)
          await sent(byte, key)
        }
        want(await inTerminal(), "a key took the keyboard away")
        await tab.keyboard.press("Control+Shift+K")
        await el("#palette[data-state=open]").waitFor()
        await shot("search")
        await tab.keyboard.press("Escape")
        await el("#palette[data-state=open]").waitFor({state: "detached"})
        await tab.waitForTimeout(300)
        want(await inTerminal(), "the keyboard does not come back from Search")
        await tab.evaluate(() => { window.sent = [] })
        await tab.keyboard.press("Control+Shift+X")
        want(!(await inTerminal()), "Ctrl+Shift+X does not leave")
        want(await el("#workbench-terminal").isVisible(), "leaving closed the terminal")
        await sent("", "leaving")
      } else {
        const keyboard = height => tab.evaluate(h => {
          h ? Object.defineProperty(visualViewport, "height", {configurable: true, value: h}) : delete visualViewport.height
          visualViewport.dispatchEvent(new Event("resize"))
        }, height)
        const finger = async (dx, dy) => {
          const box = await el(live).boundingBox()
          const x = box.x + box.width / 2, y = box.y + box.height / 2
          // Only Chromium moves a finger of its own. Elsewhere the page gets the events of one.
          if (context.browser().browserType().name() !== "chromium") {
            await tab.evaluate(async ({x, y, dx, dy}) => {
              const on = document.elementFromPoint(x, y)
              const send = (name, touches) => on.dispatchEvent(Object.assign(new Event(name, {bubbles: true, cancelable: true}), {touches, changedTouches: touches}))
              const at = part => [{identifier: 1, target: on, clientX: x + dx * part, clientY: y + dy * part}]
              send("touchstart", at(0))
              for (let n = 1; n <= 10; n++) { send("touchmove", at(n / 10)); await new Promise(done => setTimeout(done, 16)) }
              send("touchend", [])
            }, {x, y, dx, dy})
            return tab.waitForTimeout(400)
          }
          const cdp = await context.newCDPSession(tab)
          await cdp.send("Input.dispatchTouchEvent", {type: "touchStart", touchPoints: [{x, y}]})
          for (let n = 1; n <= 10; n++) {
            await cdp.send("Input.dispatchTouchEvent", {type: "touchMove", touchPoints: [{x: x + dx * n / 10, y: y + dy * n / 10}]})
            await tab.waitForTimeout(16)
          }
          await cdp.send("Input.dispatchTouchEvent", {type: "touchEnd", touchPoints: []})
          await tab.waitForTimeout(400)
        }
        await act("terminal-long")
        const screen = () => tab.evaluate(s => document.querySelector(s + " .xterm-rows").innerText, live)
        for (let n = 0; n < 60 && !(await screen()).includes("the end"); n++) await tab.waitForTimeout(100)
        await finger(-150, 0)
        want(await el("#workbench-terminal").isVisible(), "a swipe turned the tab")
        await finger(0, 200)
        want(!(await screen()).includes("the end"), "a finger does not move the lines")
        want(await el("#workbench-terminal").isVisible(), "a pull closed the sheet")
        await finger(0, -400)
        want((await screen()).includes("the end"), "a finger does not move the lines back")

        await el(live).tap()
        want(await inTerminal(), "a tap gives no keyboard")
        want(!(await el("#terminal-keys").isVisible()), "the keys show without a keyboard")
        await keyboard(460)
        await el("#terminal-keys").waitFor()
        await tab.waitForTimeout(900)
        await shot("bar")
        const fits = () => tab.evaluate(s => {
          const keys = document.getElementById("terminal-keys"), box = keys.getBoundingClientRect(), host = document.querySelector(s).getBoundingClientRect()
          return {foot: Math.round(box.bottom), host: Math.round(host.bottom - box.top), room: Math.round(host.height),
            size: getComputedStyle(document.activeElement).fontSize, low: Math.min(...[...keys.children].map(k => Math.min(k.offsetWidth, k.offsetHeight))), keys: keys.children.length}
        }, live)
        for (const full of [false, true]) {
          if (full) {
            await keyboard(0)
            await el("#workbench-full").tap()
            await tab.waitForTimeout(500)
            await el(live).tap()
            await keyboard(460)
            await tab.waitForTimeout(900)
            await shot("bar-full")
          }
          const now = await fits(), where = full ? " in full screen " : " "
          want(Math.abs(now.foot - 460) <= 2, "the bar ends" + where + "at " + now.foot)
          want(Math.abs(now.host) <= 2, "the screen and the bar" + where + "are " + now.host + " apart")
          want(now.room >= 150, "the screen has" + where + now.room + " px")
          want(now.size === "16px", "its field has " + now.size)
          want(now.low >= 44 && now.keys === 8, "a key has " + now.low + " px of " + now.keys)
        }
        await tab.evaluate(() => { window.sent = [] })
        for (const [key, bytes] of [["esc", "\x1b"], ["tab", "\t"], ["up", "\x1b[A"], ["left", "\x1b[D"]]) {
          await el("#terminal-key-" + key).tap()
          await sent(bytes, key)
          want(await inTerminal(), key + " closed the keyboard")
        }
        await el("#terminal-key-ctrl").tap()
        want(await el("#terminal-key-ctrl[aria-pressed=true]").count() === 1, "Ctrl does not hold")
        await shot("ctrl")
        await tab.keyboard.type("cc")
        await sent("\x03c", "Ctrl and two letters")
        want(await el("#terminal-key-ctrl[aria-pressed=false]").count() === 1, "Ctrl holds on")
        await tab.evaluate(() => document.activeElement.dispatchEvent(new InputEvent("input", {data: "“", inputType: "insertText", bubbles: true, composed: false})))
        await sent('"', "a curly quote")
        await keyboard(0)
        await el("#workbench-full").tap()
        await tab.waitForTimeout(400)

        // A wider screen goes sideways under a finger. A password has a field of its own.
        await el("#workbench-back").tap()
        await el("#workbench-terminal-list button[data-item]").nth(1).tap()
        await el(live + " .xterm-rows").waitFor()
        await tab.waitForTimeout(500)
        await act("terminal-native")
        await el("#terminal-sideways").waitFor()
        await finger(-150, 0)
        want(await tab.evaluate(s => document.querySelector(s).scrollLeft, live) > 60, "a finger does not move a wide screen")
        await act("terminal-no-native")
        await act("terminal-password")
        const field = el("#terminal-foot input[type=password]")
        await field.waitFor()
        await field.tap()
        await keyboard(460)
        await tab.waitForTimeout(900)
        await field.pressSequentially("salt")
        await shot("password")
        const low = await field.evaluate(f => ({size: getComputedStyle(f).fontSize, foot: Math.round(document.getElementById("terminal-foot").getBoundingClientRect().bottom)}))
        want(low.size === "16px", "the password field has " + low.size)
        want(low.foot <= 462, "the password field ends at " + low.foot)
        await tab.evaluate(() => { window.sent = [] })
        await el("#terminal-foot button[type=submit]").tap()
        await sent("salt\r", "the password")
        want(await field.inputValue() === "", "the password stays in its field")
        await keyboard(0)
        await act("terminal-no-password")
        await field.waitFor({state: "detached"})
        await el("#terminal-more-button").tap()
        await el("#terminal-more-select").tap()
        await el("#terminal-select[data-state=open]").waitFor()
        await tab.waitForTimeout(400)
        want((await el("#terminal-select-text").innerText()).includes("2 files changed"), "the sheet has no text")
        await shot("select")
      }
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await shot("miss").catch(() => {})
    } finally { await context.close() }
  }
  await act("terminals-off")
  if (misses.length) throw Error(misses.join(" | "))
}
