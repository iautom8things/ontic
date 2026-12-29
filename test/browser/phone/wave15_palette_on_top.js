// Cmd K over every kind of surface (ontic.web.shell.req.palette_on_top). It
// opens each one, presses the key from wherever the focus is, and holds the
// palette to three things: it is drawn on top, Escape closes it alone, and the
// page under it is as it was: the same layers, focus, caret, text, selection
// and scroll. The sweep at the end presses it over whatever each page's own
// openers open, so a new sheet or menu is covered the day it lands.
async page => {
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir)
  const origin = new URL(page.url()).origin
  const review = "/chat/" + process.env.ONTIC_REVIEW_THREAD
  const failed = []

  for (const width of [1440, 390]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, reducedMotion: "reduce",
      hasTouch: phone, isMobile: phone, viewport: {width, height: phone ? 844 : 900}})
    tab.setDefaultTimeout(8000)
    const el = selector => tab.locator(selector)
    const frame = () => tab.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))))
    const shot = name => tab.screenshot({path: proof + "/palette-" + name + "-" + width + ".png"})
    const go = async path => {
      await tab.goto(origin + path)
      await el(".phx-connected #shell-keys, .phx-connected#shell-keys, [data-phx-main].phx-connected").first().waitFor()
      await frame()
    }
    const look = () => tab.evaluate(() => {
      const active = document.activeElement
      const layers = [...document.querySelectorAll("[data-state=open]")]
        .filter(e => e.id && !e.closest("#palette-top") && e.matches(".o-sheet, [data-kind], dialog")).map(e => e.id)
      const same = window.__was === active
      window.__was = active
      return {
        same, state: JSON.stringify({
          layers, active: active.id || active.tagName, value: active.value, caret: [active.selectionStart, active.selectionEnd],
          words: getSelection().toString(), scroll: document.getElementById("main")?.scrollTop,
          fields: [...document.querySelectorAll("textarea, input:not([type=hidden])")]
            .filter(f => !f.closest("#palette-top")).map(f => f.value),
          picking: "picking" in document.documentElement.dataset, path: location.pathname + location.search,
        }),
      }
    })
    const over = async (name, press) => {
      const say = why => failed.push(width + " " + name + ": " + why)
      await look()
      const before = await look()
      await (press ? press() : tab.keyboard.press("ControlOrMeta+k"))
      try {
        await tab.waitForFunction(() => document.activeElement?.id === "palette-query", null, {timeout: 3000})
      } catch { return say("the palette did not open") }
      const top = await tab.evaluate(() => {
        const box = document.getElementById("palette").getBoundingClientRect()
        return [[0.5, 0.1], [0.1, 0.5], [0.9, 0.9]].every(([x, y]) =>
          document.elementFromPoint(box.left + box.width * x, box.top + box.height * y)?.closest("#palette"))
      })
      if (!top) say("something covers the palette")
      await tab.keyboard.type("zq")
      if (name.includes("*")) await shot(name.replace(/\W+/g, "-"))
      await tab.keyboard.press("Escape")
      await el("#palette").waitFor({state: "hidden"})
      await frame()
      const after = await look()
      // Tapped open, the focus is back on the Search they tapped.
      if (press) for (const one of [before, after]) one.state = one.state.replace(/"active".*?"words"/, '"words"')
      if (after.state !== before.state) say("the page changed\n  " + before.state + "\n  " + after.state)
      if (!press && !after.same) say("focus did not come back")
      await el("#palette-query").evaluate(e => { e.value = ""; e.dispatchEvent(new Event("input", {bubbles: true})) })
    }

    try {
      await go("/chat/triage-pm")
      await el("#loading-history").waitFor({state: "detached"})
      await over("the page*")
      const field = el("#composer-input")
      await field.click()
      await field.fill("A half-written answer")
      await field.evaluate(e => e.setSelectionRange(2, 6))
      await over("a text field")
      await field.fill("")
      await field.evaluate(e => e.blur())
      await tab.evaluate(() => {
        const p = [...document.querySelectorAll("#entries [data-entry=agent] p")].at(-1)
        getSelection().selectAllChildren(p)
      })
      await over("selected text")
      await tab.evaluate(() => getSelection().removeAllRanges())
      await tab.keyboard.press("?")
      await el("#shortcuts[data-state=open]").waitFor()
      await tab.waitForFunction(() => document.activeElement?.closest("#shortcuts"))
      await over("a dialog")
      await tab.keyboard.press("Escape")
      await el("#shortcuts").waitFor({state: "hidden"})
      await tab.waitForTimeout(300)

      // The annotator, and the picker that owns every key while it is on.
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap", {detail: {part: true}})))
      await el("[data-pick-hint]").waitFor()
      await over("the part picker")
      await tab.keyboard.press("Escape")
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
      await el("#annotator[data-state=open]").waitFor()
      await el("#annotator-comment").fill("Move this")
      await over("the annotator*")
      if (phone) await over("the annotator by its Search", () => el("#annotator-search").tap())
      await tab.keyboard.press("Escape")
      await el("#annotator").waitFor({state: "hidden"})
      await tab.waitForTimeout(300)

      // A decision, half answered, then a look at another thread and back.
      await go(phone ? "/threads" : "/chat/ontic-pm")
      await el("#act-thread-row-release-desk").click()
      await el("#shell-quick-act-sheet").waitFor()
      const at = el("#shell-quick-act-place"), note = el("#shell-quick-act-choices textarea")
      await at.filter({hasText: "1 of"}).waitFor()
      await el("#shell-quick-act-after").click()
      await at.filter({hasText: "2 of"}).waitFor()
      if (!await note.count()) {
        await el("#shell-quick-act-before").click()
        await at.filter({hasText: "1 of"}).waitFor()
      }
      await note.fill("After the import")
      await tab.waitForTimeout(400)
      await over("a decision*")
      const place = await at.innerText()
      await tab.keyboard.press("ControlOrMeta+k")
      await el("#palette-query").fill("Triage PM")
      await el("#palette-options a[href='/chat/triage-pm']").first().click()
      await tab.waitForURL("**/chat/triage-pm")
      await el("#shell-quick-act-sheet").waitFor({state: "detached"})
      await el("#comeback").waitFor()
      await shot("comeback")
      await el("#comeback-go").click()
      await el("#shell-quick-act-sheet[data-state=open]").waitFor()
      await tab.waitForTimeout(300)
      if (await at.innerText() !== place) failed.push(width + " back on another item")
      if (await note.inputValue() !== "After the import") failed.push(width + " lost the note")
      await shot("came-back")

      // The expanded widget sits in the browser's top layer, and its frame
      // keeps the keyboard to itself.
      await go(review)
      const widget = el("#entries [data-widget]").first()
      await widget.scrollIntoViewIfNeeded()
      await widget.locator("[data-widget-act=expand]").click()
      if (!phone) await widget.locator("[data-widget-act=expand]").click()
      await el("dialog[data-state=open]").waitFor()
      await over("an expanded widget")
      await widget.frameLocator("iframe").locator("input[type=text]").fill("Nightly")
      await over("a widget's own field*")
      if (phone) await over("the widget by its Search", () => el("dialog[data-state=open] [data-sheet-search]").tap())
      await tab.keyboard.press("Escape")

      let opened = 0
      for (const path of ["/", "/chat/triage-pm", review, "/threads", "/projects", "/projects/triage", "/workers", "/tickets",
        "/agents", "/agents/triage-pm", "/prs", "/schedules", "/instances", "/settings", "/usage", "/sessions", "/look"]) {
        await go(path)
        const ids = await tab.evaluate(() => [...document.querySelectorAll("[aria-haspopup]")]
          .filter(e => e.id && e.getAttribute("aria-controls") !== "palette" && e.checkVisibility() && !e.disabled).map(e => e.id))
        // Rows repeat one opener, so three of a kind are enough.
        const kinds = {}
        for (const id of ids) {
          const kind = id.replace(/[0-9a-f]{4,}|\d+/g, "#").split("-").slice(0, 3).join("-")
          if ((kinds[kind] = (kinds[kind] || 0) + 1) > 2) continue
          const opener = el('[id="' + id + '"]')
          try { await opener.click({timeout: 1500}) } catch { continue }
          await tab.waitForTimeout(250)
          // A sheet takes the focus a moment after it opens. Some openers keep it.
          await tab.waitForFunction(id => document.activeElement?.id !== id, id, {timeout: 1000}).catch(() => {})
          if (new URL(tab.url()).pathname !== new URL(origin + path).pathname) { await go(path); continue }
          opened++
          await over(path + " " + id)
          for (let i = 0; i < 3; i++) await tab.keyboard.press("Escape")
          await tab.waitForTimeout(150)
        }
      }
      console.log("Opened " + opened + " surfaces at " + width)
      if (opened < 10) failed.push(width + " the sweep opened only " + opened)
    } catch (error) {
      await shot("stuck")
      failed.push(width + " " + error.message + error.stack.split("\n").filter(l => l.includes("palette_on_top")).slice(0, 2).join(" "))
    } finally { await tab.close() }
  }
  if (failed.length) throw Error("Palette: " + failed.length + " failed\n" + failed.join("\n"))
}
