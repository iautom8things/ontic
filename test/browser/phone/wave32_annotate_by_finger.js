// Annotate page with a finger, from the first tap to the thread that gets it
// (ontic.web.shell.req.more_sheet, ontic.web.shell.req.page_annotator): both ways in stand in
// view as More opens, and every step works by touch with the keyboard up.
async (page, {requests}) => {
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir)
  const origin = new URL(page.url()).origin
  const webkit = process.env.ONTIC_BROWSER === "webkit"
  const failed = []

  for (const [width, height, colorScheme] of [[390, 844, "light"], [390, 844, "dark"], [320, 568, "light"]]) {
    const tab = await page.context().browser().newPage({storageState, colorScheme, reducedMotion: "reduce",
      hasTouch: true, isMobile: true, deviceScaleFactor: 2, viewport: {width, height}})
    tab.setDefaultTimeout(15000)
    // No test browser has a touch keyboard, so this one takes its part of the visual viewport.
    await tab.addInitScript(() => {
      let keyboard = 0
      const real = window.visualViewport, height = Object.getOwnPropertyDescriptor(VisualViewport.prototype, "height")
      Object.defineProperty(real, "height", {configurable: true, get: () => height.get.call(real) - keyboard})
      window.__keyboard = px => { keyboard = px; real.dispatchEvent(new Event("resize")) }
    })
    const el = selector => tab.locator(selector)
    const say = why => failed.push(width + " " + colorScheme + ": " + why)
    tab.on("pageerror", error => say("page error: " + error.message))
    const shot = name => tab.screenshot({path: proof + "/finger-" + name + "-" + width + "-" + colorScheme + ".png"})
    const go = async path => {
      await tab.goto(origin + path)
      await el("[data-phx-main].phx-connected").waitFor()
      await tab.waitForTimeout(400)
    }
    // One finger down, along and up.
    const drag = async (from, to) => {
      const steps = Array.from({length: 9}, (_, i) => from.map((v, axis) => v + (to[axis] - v) * i / 8))
      if (!webkit) {
        const cdp = await tab.context().newCDPSession(tab)
        const touch = (type, at) => cdp.send("Input.dispatchTouchEvent", {type, touchPoints: at ? [{x: at[0], y: at[1]}] : []})
        await touch("touchStart", steps[0])
        // At a finger's pace. Chromium takes the tap after an instant drag for part of it.
        for (const at of steps.slice(1)) { await tab.waitForTimeout(16); await touch("touchMove", at) }
        await tab.waitForTimeout(60)
        return touch("touchEnd")
      }
      // Playwright's WebKit only taps, so these are the pointer events a finger gives.
      await tab.evaluate(steps => {
        const target = document.elementFromPoint(...steps[0])
        target.setPointerCapture = () => {}
        const fire = (type, [x, y]) => target.dispatchEvent(new PointerEvent(type, {bubbles: true, cancelable: true,
          pointerId: 7, pointerType: "touch", isPrimary: true, button: type === "pointermove" ? -1 : 0, clientX: x, clientY: y}))
        fire("pointerdown", steps[0])
        for (const at of steps.slice(1)) fire("pointermove", at)
        fire("pointerup", steps.at(-1))
      }, steps)
    }
    // What a finger needs of a control: whole in view above the keyboard, not covered, 44 px tall.
    const reach = async (selector, keyboard = 0) => {
      const why = await el(selector).evaluate((e, bottom) => {
        const b = e.getBoundingClientRect()
        const top = document.elementFromPoint(b.left + b.width / 2, b.top + b.height / 2)
        if (b.top < 0 || b.left < 0 || b.right > innerWidth || b.bottom > bottom) return "lies out of view at " + [b.left, b.top, b.right, b.bottom].map(Math.round)
        if (!e.contains(top)) return "is covered by " + (top?.id || top?.tagName)
        if (b.height < 44) return "is " + b.height + " px tall"
      }, height - keyboard)
      if (why) say(selector + " " + why)
    }
    const more = async () => {
      await el("#tab-more").tap()
      await el("#more-sheet[data-state=open]").waitFor()
      await tab.waitForTimeout(500)
      await reach("#more-snap")
      await reach("#more-part")
    }
    const write = async words => {
      await el("#annotator-comment").tap()
      if (await tab.evaluate(() => document.activeElement?.id) !== "annotator-comment") say("a tap does not start the comment")
      const keyboard = Math.round(height * 0.4)
      await tab.evaluate(px => window.__keyboard(px), keyboard)
      await tab.waitForTimeout(800)
      await tab.keyboard.type(words)
      if (await el("#annotator-comment").evaluate(e => parseFloat(getComputedStyle(e).fontSize)) < 16) say("the page zooms in on the comment")
      await reach("#annotator-comment", keyboard)
      await reach("#annotator-send", keyboard)
      return () => tab.evaluate(() => window.__keyboard(0))
    }
    const pixels = () => el("#annotator-canvas").evaluate(e => e.toDataURL())
    const mark = async () => {
      const before = await pixels()
      const {x, y, width: w, height: h} = await el("#annotator-canvas").boundingBox()
      const stage = await el("#annotator-stage").boundingBox()
      const bottom = Math.min(y + h, stage.y + stage.height)
      await drag([x + w * 0.2, y + (bottom - y) * 0.3], [x + w * 0.7, y + (bottom - y) * 0.6])
      await tab.waitForTimeout(600)
      if (await pixels() === before) say("a finger draws nothing")
    }
    const words = "Fewer rows " + width + " " + colorScheme
    try {
      // From More: the picture of the page, a mark, the words, and the thread they find for it.
      for (const path of ["/", "/projects", "/settings", "/prs"]) {
        await go(path)
        await more()
        if (path === "/prs") break
        // The sheet has a place in the browser's history, which it gives back as it closes.
        await tab.keyboard.press("Escape")
        await el("#more-sheet").waitFor({state: "hidden"})
        await tab.waitForTimeout(300)
      }
      await shot("1-more")
      await el("#more-snap").tap()
      await el("#annotator-canvas").waitFor()
      await tab.waitForTimeout(300)
      if (await el("#more-sheet").isVisible()) say("More stays open under the picture")
      await mark()
      await shot("2-marked")
      const down = await write(words)
      await shot("3-comment")
      await down()
      await el("#annotator-cancel").tap()
      await el("#annotator").waitFor({state: "detached"})

      // From a thread's own menu: marked, written with the keyboard up, sent, and it arrives there.
      await go("/instances/sparebox/chat/triage-pm")
      await el("#thread-more-toggle").tap()
      await el("#thread-more[data-state=open]").waitFor()
      await tab.waitForTimeout(400)
      await reach("#thread-more-annotate")
      await shot("4-thread-menu")
      await el("#thread-more-annotate").tap()
      await el("#annotator-canvas").waitFor()
      await tab.waitForTimeout(300)
      await mark()
      await write(words)
      await shot("5-send")
      await el("#annotator-send").tap()
      await el("#annotator").waitFor({state: "detached"})
      await tab.evaluate(() => window.__keyboard(0))
      await el("#toast-info-text", {hasText: "Sent to sparebox"}).waitFor()
      await shot("6-sent")
      if (!requests().some(r => r.startsWith("send picture") && r.includes(words))) say("the thread got no picture with the words")

      // A part of the page, picked with a tap that does nothing else, for a thread they find.
      await go("/prs")
      await more()
      await el("#more-part").tap()
      await el("[data-pick-hint]").waitFor()
      await tab.waitForTimeout(400)
      await reach("[data-pick-stop]")
      if (await el("[data-pick-words]").evaluate(e => e.scrollWidth > e.clientWidth)) say("the hint is cut off")
      await shot("7-pick")
      await tab.getByText("Watch PR", {exact: true}).filter({visible: true}).first().tap()
      await el("#annotator-about", {hasText: "Watch PR"}).waitFor()
      await el("#annotator-canvas").waitFor()
      if (await el(".o-sheet[data-state=open]:not(#annotator)").count()) say("the tap that picks reached the page")
      await el("#annotator-destination-button").tap()
      await tab.getByText("Another thread", {exact: true}).filter({visible: true}).last().tap()
      await el("#annotator-find-q").fill("triage")
      await tab.locator("[id^=annotator-target-]", {hasText: "sparebox"}).first().tap()
      await tab.waitForTimeout(300)
      await shot("8-picked")
      await write("A part: " + words)
      await shot("9-written")
      await el("#annotator-send").tap()
      await el("#annotator").waitFor({state: "detached"})
      await el("#toast-info-text", {hasText: "Sent to"}).waitFor()
      await tab.evaluate(() => window.__keyboard(0))
      await tab.waitForTimeout(300)
      await shot("10-sent")
      if (!requests().some(r => r.startsWith("send picture") && r.includes("A part: " + words))) say("the thread got no picture of the part")
    } catch (error) { say(error.message.split("\n").slice(0, 3).join(" ")); await shot("failed") }
    await tab.close()
  }
  if (failed.length) throw Error(failed.join(" | "))
}
