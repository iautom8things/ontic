// Another thread in the annotator, by keyboard alone
// (ontic.web.shell.req.annotation_send): the search has the focus as it opens,
// the arrows light a row, and Enter sends what they wrote or drew, or moves to
// the comment while there is nothing to send.
async (page, {requests}) => {
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir)
  const origin = new URL(page.url()).origin
  const failed = []

  for (const width of [1440, 390]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, reducedMotion: "reduce",
      hasTouch: phone, isMobile: phone, viewport: {width, height: phone ? 844 : 900}})
    tab.setDefaultTimeout(15000)
    // The linked machine here takes pictures. While `old`, the server's answer to Enter says it does not.
    let old = false
    await tab.routeWebSocket(/\/live\/websocket/, ws => {
      const server = ws.connectToServer()
      server.onMessage(text => ws.send(old && typeof text === "string" ? text.replace('"words_only":false', '"words_only":true') : text))
    })
    const say = why => failed.push(width + " search: " + why)
    const el = selector => tab.locator(selector)
    const annotator = el("#annotator"), canvas = el("#annotator-canvas")
    const shot = name => tab.screenshot({path: proof + "/annotate-search-" + name + "-" + width + ".png"})
    const focused = id => tab.waitForFunction(id => document.activeElement?.id === id, id)
    const lit = () => el("#annotator-targets [aria-selected=true]").getAttribute("id")
    const lights = id => tab.waitForFunction(id =>
      document.querySelector("#annotator-targets [aria-selected=true]")?.id === id, id)
    const open = async () => {
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
      await canvas.waitFor()
    }
    const another = async () => {
      await el("#annotator-destination-button").click()
      await el(phone ? "#annotator-destination-sheet [data-value=other]" : "#annotator-destination-menu [data-value=other]").click()
      await focused("annotator-find-q")
    }
    const linked = "annotator-target-peer-sparebox--triage-pm"
    // The annotator closes once the send is through.
    const sent = async words => {
      await annotator.waitFor({state: "detached"})
      if (!requests().some(r => r.startsWith("send picture") && r.includes(words))) say("the linked machine did not get " + words)
    }
    try {
      await tab.goto(origin + "/chat/ontic-pm")
      await el("[data-phx-main].phx-connected").waitFor()
      await tab.evaluate(() => new Promise(done => { indexedDB.deleteDatabase("ontic-drawings").onsuccess = done }))

      // A comment is there, so typing a name and Enter, faster than the filter, sends it.
      await open()
      await el("#annotator-comment").fill("Sent by keyboard " + width)
      await another()
      await shot("open")
      const first = await lit()
      await tab.keyboard.press("ArrowDown")
      await tab.waitForFunction(id => document.querySelector("#annotator-targets [aria-selected=true]")?.id !== id, first)
      const second = await lit()
      await shot("arrow")
      await tab.keyboard.press("ArrowUp")
      await lights(first)
      // Up from the first goes to the last one in reach, scrolled into view.
      await tab.keyboard.press("ArrowUp")
      await tab.waitForFunction(ids => !ids.includes(document.querySelector("#annotator-targets [aria-selected=true]")?.id), [first, second])
      const inView = await el("#annotator-targets [aria-selected=true]").evaluate(row => {
        const a = row.getBoundingClientRect(), b = row.parentElement.getBoundingClientRect()
        return a.top >= b.top - 1 && a.bottom <= b.bottom + 1
      })
      if (!inView) say("the lit row is out of view")
      if (!await el("#annotator-send").isDisabled()) say("Send is on before a pick")
      // A held Enter, as from the picker, picks nothing.
      await el("#annotator-find-q").evaluate(e => e.dispatchEvent(new KeyboardEvent("keydown", {key: "Enter", repeat: true, bubbles: true, cancelable: true})))
      await tab.waitForTimeout(300)
      if (!await annotator.count() || !await el("#annotator-send").isDisabled()) say("a held Enter picked")
      await tab.keyboard.type("sparebox")
      await tab.keyboard.press("Enter")
      await sent("Sent by keyboard " + width)
      await el("#toast-info-text", {hasText: "Sent to sparebox"}).waitFor()

      // Nothing written or drawn: Enter picks, and the comment is next.
      await open()
      await another()
      await tab.keyboard.type("no such thread")
      await tab.keyboard.press("Enter")
      await el("#annotator-targets", {hasText: "No agent or thread matches."}).waitFor()
      await focused("annotator-find-q")
      await el("#annotator-find-q").fill("sparebox")
      await lights(linked)
      await tab.keyboard.press("Enter")
      await focused("annotator-comment")
      if (await el("#annotator-send").isDisabled()) say("Enter picked nothing")
      await shot("comment")
      await tab.keyboard.type("Written after " + width)
      await tab.keyboard.press("ControlOrMeta+Enter")
      await sent("Written after " + width)

      // A drawing is enough. A click picks and sends nothing.
      await open()
      const {x, y, width: w, height: h} = await canvas.boundingBox()
      await tab.mouse.move(x + w * 0.2, y + h * 0.3)
      await tab.mouse.down()
      await tab.mouse.move(x + w * 0.7, y + h * 0.5, {steps: 6})
      await tab.mouse.up()
      await another()
      // A machine that would drop the drawing: Enter picks it and leaves Send to them.
      old = true
      const held = requests().length
      await tab.keyboard.type("sparebox")
      await tab.keyboard.press("Enter")
      await focused("annotator-comment")
      await tab.waitForTimeout(500)
      if (!await annotator.isVisible() || requests().length !== held) say("a drawing went where it would be dropped")
      if (await el("#annotator-send").isDisabled()) say("Send is off after the pick")
      old = false
      await el("#" + linked).click()
      await tab.waitForFunction(() => !document.querySelector("#annotator-send").disabled)
      if (!await annotator.isVisible()) say("a click sent it")
      const before = requests().length
      await el("#annotator-find-q").focus()
      await tab.keyboard.press("Enter")
      await annotator.waitFor({state: "detached"})
      if (requests().length !== before + 1) say("the drawing did not go once")

      await open()
      await another()
      await tab.keyboard.press("Escape")
      await annotator.waitFor({state: "detached"})
    } catch (error) {
      say(error.message.split("\n")[0])
      await shot("failed")
    }
    await tab.close()
  }
  if (failed.length) throw Error(failed.join("\n"))
}
