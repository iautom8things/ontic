// Annotate page over every kind of surface (ontic.web.shell.req.page_annotator):
// it opens on top with a picture of what was open, which stays open, the
// palette comes and goes over it with the drawing intact, and a drawing
// survives a reload and a close (ontic.web.shell.req.annotation_drafts).
// It runs before wave15_quick_act.js, which answers the fixture's decisions.
async (page, {requests}) => {
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir)
  const origin = new URL(page.url()).origin
  const review = "/chat/" + process.env.ONTIC_REVIEW_THREAD
  const failed = []

  for (const width of [1440, 390]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, reducedMotion: "reduce",
      hasTouch: phone, isMobile: phone, viewport: {width, height: phone ? 844 : 900}})
    tab.setDefaultTimeout(15000)
    const el = selector => tab.locator(selector)
    const canvas = el("#annotator-canvas"), annotator = el("#annotator")
    const shot = name => tab.screenshot({path: proof + "/annotate-" + name.replace(/\W+/g, "-") + "-" + width + ".png"})
    const press = selector => tab.evaluate(s => document.querySelector(s).click(), selector)
    const pixels = () => canvas.evaluate(e => e.toDataURL())
    const draw = async () => {
      const {x, y, width: w, height: h} = await canvas.boundingBox()
      await tab.mouse.move(x + w * 0.2, y + h * 0.3)
      await tab.mouse.down()
      await tab.mouse.move(x + w * 0.7, y + h * 0.5, {steps: 6})
      await tab.mouse.up()
    }
    const go = async path => {
      await tab.goto(origin + path)
      await el("[data-phx-main].phx-connected").waitFor()
      await tab.waitForTimeout(300)
    }
    const surfaces = [
      ["thread", "/chat/triage-pm"],
      ["linked machine's thread", "/instances/sparebox/chat/triage-pm"],
      ["decision dialog", "/threads", () => el("#act-thread-row-release-desk").click(), "#shell-quick-act-sheet"],
      ["ticket drawer", "/chat/triage-pm", () => tab.keyboard.press("ControlOrMeta+b"), "#bw-quick-drawer"],
      ["evidence", "/chat/triage-pm", () => el("#entries a[id^=run-][id$=-evidence]").last().click(), "#evidence-drawer"],
      ["diff", review, () => press("#diff-drawer-toggle"), "#diff-sheet"],
      ["expanded widget", review, async () => {
        await el("[data-widget-act=expand]").first().waitFor({state: "attached"})
        await tab.waitForTimeout(500)
        await el("[data-widget-act=expand]").first().click()
        // On the desk the panel on the right comes first.
        if (!phone) await el("[data-side] [data-widget-act=expand]").click()
      }, "dialog[id$=-expand]:modal"],
      ["settings menu", "/threads", () => press(phone ? "#tab-more" : "#rail-settings"), phone ? "#more-sheet" : "#rail-settings-sheet"],
      ["machine", "/instances?tab=machines&item=sparebox", null, "#peer-sheet"],
      ["message menu", "/chat/triage-pm", () => el("#entries [data-entry=you] [data-bubble]").last().click({button: "right"}), "#msg-ctx-menu-menu", "goes"],
      ["settings", "/settings"], ["pull requests", "/prs"], ["ticket", "/tickets/local/ont-ab12"],
    ]
    for (const [name, path, open, surface, goes] of surfaces) {
      const say = why => failed.push(width + " " + name + ": " + why)
      try {
        await go(path)
        await open?.()
        if (surface) await el(surface).waitFor()
        await tab.keyboard.press("ControlOrMeta+Shift+s")
        await canvas.waitFor()
        const top = await annotator.evaluate(e => {
          const box = e.getBoundingClientRect()
          return [[0.5, 0.5], [0.1, 0.1], [0.9, 0.9]].every(([x, y]) =>
            e.contains(document.elementFromPoint(box.left + box.width * x, box.top + box.height * y)))
        })
        if (!top) say("something covers the annotator")
        if (surface && !goes && !await el(surface).evaluate(e => e.matches(":modal") || e.dataset.state === "open")) say("it closed under the annotator")
        await draw()
        const drawn = await pixels()
        await tab.keyboard.press("ControlOrMeta+k")
        await tab.waitForFunction(() => document.activeElement?.id === "palette-query")
        await tab.keyboard.press("Escape")
        await el("#palette").waitFor({state: "hidden"})
        if (!await annotator.isVisible() || await pixels() !== drawn) say("the palette took the drawing")
        await shot(name)
        await tab.keyboard.press("Escape")
        await annotator.waitFor({state: "detached"})
        if (surface && !goes && !await el(surface).isVisible()) say("closing the annotator closed it too")
      } catch (error) { say(error.message.split("\n")[0]) }
    }

    const say = why => failed.push(width + " drawing: " + why)
    await go("/chat/ontic-pm")
    await tab.evaluate(() => new Promise(done => { indexedDB.deleteDatabase("ontic-drawings").onsuccess = done }))
    await el("#composer-input").fill("Half a sentence")
    await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
    await canvas.waitFor()
    await draw()
    await el("#annotator-comment").fill("Make this shorter")
    await tab.waitForTimeout(600)
    const drawn = await pixels()
    const same = async why => {
      await canvas.waitFor()
      await tab.waitForFunction(() => document.querySelector("#annotator-comment").value === "Make this shorter")
      await tab.waitForTimeout(300)
      if (await pixels() !== drawn) say(why)
    }
    // Playwright's WebKit is a private window, and there a browser keeps no drawing.
    if (process.env.ONTIC_BROWSER !== "webkit") {
      await tab.reload()
      await same("a reload lost it")
      await tab.keyboard.press("Escape")
      await annotator.waitFor({state: "detached"})
      await tab.reload()
      await el("[data-phx-main].phx-connected").waitFor()
      await tab.waitForTimeout(500)
      if (await annotator.count()) say("a closed annotator opened again")
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
      await el("#annotator-earlier-back").click()
      await same("closing lost it")
    }
    await el("#annotator-attach").click()
    await annotator.waitFor({state: "detached"})
    await el("#composer [data-draft-image]").waitFor()

    // Send: to the linked thread they are in, and as the answer to a decision.
    const compose = async words => {
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
      await canvas.waitFor()
      await draw()
      await el("#annotator-comment").fill(words)
    }
    const sent = async to => {
      await el("#annotator-send").click()
      await annotator.waitFor({state: "detached"})
      await el("#toast-info-text", {hasText: "Sent to " + to}).waitFor()
    }
    await go("/instances/sparebox/chat/triage-pm")
    await compose("Too many rows " + width)
    if (!await el("#annotator-destination-button").innerText().then(t => t.includes("This thread on sparebox"))) say("the linked thread does not lead")
    await shot("linked send")
    await sent("sparebox")
    if (!requests().some(r => r.startsWith("send picture") && r.includes("Too many rows " + width) && r.includes("/instances/sparebox/chat/triage-pm"))) say("the linked machine got no drawing")
    if (!phone) {
      await go("/threads")
      await el("#act-thread-row-release-desk").click()
      await el("#shell-quick-act-sheet").waitFor()
      await compose("The rows look right")
      await el("#annotator-choice-button").click()
      await tab.locator("#annotator-choice-menu [data-value='Ship tonight']").click()
      await el("#annotator-to[data-choice='Ship tonight']").waitFor()
      await shot("decision send")
      // wave15_quick_act.js needs the decision open, so this one is not sent.
      await tab.keyboard.press("Escape")
      await annotator.waitFor({state: "detached"})
    }
    await go("/chat/ontic-pm")
    await tab.evaluate(() => new Promise(done => { indexedDB.deleteDatabase("ontic-drawings").onsuccess = done }))
    // No agent can start here, so the thread refuses it and the drawing stays.
    await compose("Not lost")
    const drawing = await pixels()
    await el("#annotator-send").click()
    await el("#annotator-unsent").waitFor()
    if (await pixels() !== drawing || await el("#annotator-comment").inputValue() !== "Not lost") say("a refusal lost it")
    await shot("refused")
    await tab.keyboard.press("Escape")
    await annotator.waitFor({state: "detached"})
    await tab.evaluate(() => new Promise(done => { indexedDB.deleteDatabase("ontic-drawings").onsuccess = done }))

    // With no picture from the server, one of their own is a tap away.
    await tab.route("**/snaps/page", route => route.fulfill({status: 503, contentType: "application/json", body: '{"error":"no_browser"}'}))
    await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
    await el("#annotator-add").waitFor()
    await shot("no picture")
    if (await el("#annotator-earlier").isVisible()) say("offered a drawing that was sent")
    const [chooser] = await Promise.all([tab.waitForEvent("filechooser"), el("#annotator-add").click()])
    await chooser.setFiles({name: "mine.png", mimeType: "image/png", buffer: await tab.screenshot()})
    await canvas.waitFor()
    await tab.close()
  }
  if (failed.length) throw Error(failed.join("\n"))
}
