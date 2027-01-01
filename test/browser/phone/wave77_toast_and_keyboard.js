// With the keyboard open on the phone, a toast covers neither the field with the cursor nor the
// tabs and Close of a sheet, and its Undo takes a tap (ontic.web.shell.req.placement).
async (page) => {
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const colorScheme of ["light", "dark"]) {
    const tab = await page.context().browser().newPage({storageState, viewport: {width: 390, height: 844}, hasTouch: true, isMobile: true, colorScheme, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    // A pin from the keyboard brings a toast with Undo.
    const pinned = async () => {
      await tab.goto(new URL("/chat/triage-pm", page.url()).href)
      await tab.locator(".phx-connected #composer-input").waitFor()
      await tab.waitForTimeout(500)
      await tab.evaluate(() => document.activeElement.blur())
      await tab.keyboard.press("p")
      await tab.locator("#toast-info-undo").waitFor()
    }
    const keyboard = () => tab.evaluate(() => {
      Object.defineProperty(visualViewport, "height", {configurable: true, value: 460})
      visualViewport.dispatchEvent(new Event("resize"))
    })
    const look = async (name, field, sheet) => {
      await tab.locator("html[data-keyboard-open]").waitFor({state: "attached"})
      await tab.waitForTimeout(500)
      await tab.screenshot({path: proof + "/toast-keyboard-" + name + "-" + colorScheme + ".png"})
      const at = await tab.evaluate(([field, sheet]) => {
        const box = s => { const r = document.querySelector(s).getBoundingClientRect(); return [Math.round(r.top), Math.round(r.bottom)] }
        const undo = document.querySelector("#toast-info-undo"), r = undo.getBoundingClientRect()
        return {toast: box("#toast-info"), field: box(field), close: sheet ? box("#bwq-close") : box("#thread-header"), cursor: document.activeElement === document.querySelector(field),
          undo: undo.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2))}
      }, [field, sheet])
      const apart = ([top, bottom]) => at.toast[1] <= top || at.toast[0] >= bottom
      const say = what => misses.push(colorScheme + " " + name + " " + what + ": " + JSON.stringify(at))
      if (!at.cursor) say("the field has no cursor")
      if (!apart(at.field)) say("the toast covers the field")
      if (!apart(at.close)) say("the toast covers the top row")
      if (at.toast[0] < 0 || at.toast[1] > 460) say("the toast is out of sight")
      if (!at.undo) say("Undo is covered")
      return at
    }
    const undone = async name => {
      await tab.locator("#toast-info-undo").tap()
      await tab.locator("#toast-info").waitFor({state: "detached"}).catch(() => misses.push(colorScheme + " " + name + " Undo did nothing"))
    }
    try {
      await pinned()
      await tab.keyboard.press("ControlOrMeta+b")
      await tab.locator("#bwq-filters-q:focus").waitFor()
      await keyboard()
      // Its search field stands right under the tabs, so the toast goes to the lower end.
      const search = await look("search", "#bwq-filters-q", true)
      if (search.toast[1] !== 452) misses.push(colorScheme + " the toast is not right above the keyboard: " + search.toast)
      // A field further down leaves it under the tabs.
      await tab.evaluate(() => {
        const field = Object.assign(document.createElement("input"), {id: "probe-field", className: "block w-full border border-edge"})
        field.style.marginTop = "90px"
        document.getElementById("bwq-workbench").append(field)
        field.focus()
      })
      const lower = await look("lower-field", "#probe-field", true)
      if (lower.toast[0] - lower.close[1] > 40) misses.push(colorScheme + " the toast left its place under the tabs: " + JSON.stringify(lower))
      await undone("sheet")
      if (!await tab.locator("#bw-quick-drawer[data-state=open]").count()) misses.push(colorScheme + " Undo closed the sheet")

      await pinned()
      await tab.locator("#composer-input").tap()
      await keyboard()
      await look("composer", "#composer-input", false)
      await tab.locator("#composer-input").fill("A longer draft line\n".repeat(12))
      await look("composer-long", "#composer-input", false)
      await undone("composer")
    } catch (error) {
      misses.push(colorScheme + " " + error.message.split("\n").slice(0, 3).join(" "))
      await tab.screenshot({path: proof + "/toast-keyboard-failed-" + colorScheme + ".png"}).catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
