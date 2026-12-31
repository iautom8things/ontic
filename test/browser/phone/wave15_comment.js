// Comment on words they selected, without a picture
// (ontic.web.shell.req.selection_comment): the bar beside a selection on each
// kind of surface, what it carries, the send and the kept copy.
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
    const bar = el("#selection-bar"), comment = el("[data-selection-comment]"), quote = el("[data-selection-quote]")
    const annotator = el("#annotator"), field = el("#annotator-comment")
    const shot = name => tab.screenshot({path: proof + "/comment-" + name.replace(/\W+/g, "-") + "-" + width + ".png"})
    tab.on("pageerror", e => failed.push(width + " page error: " + e.message))
    const press = selector => tab.evaluate(s => document.querySelector(s).click(), selector)
    const hit = locator => phone ? locator.tap() : locator.click()
    const go = async path => {
      await tab.goto(origin + path)
      await el("[data-phx-main].phx-connected").waitFor()
      await tab.waitForTimeout(300)
    }
    // From the start of the first match to the end of the last.
    const select = async (from, to = from) => {
      await el(from).first().waitFor()
      await tab.evaluate(([from, to]) => {
        const first = document.querySelector(from), last = document.querySelector(to)
        first.scrollIntoView({block: "center"})
        const range = document.createRange()
        range.setStart(first, 0)
        range.setEnd(last, last.childNodes.length)
        getSelection().removeAllRanges()
        getSelection().addRange(range)
      }, [from, to])
      await bar.waitFor()
      await tab.waitForTimeout(100)
    }
    // The call a linked thread waits on, whichever element draws it. Its row is a button, whose
    // words no finger selects, so on the phone they open it first.
    const mark = async () => {
      const call = tab.getByText("rm -rf /srv/old-cases").filter({visible: true})
      if (phone) {
        await call.last().tap()
        await el("#thread-workbench[data-state=open]").waitFor()
        await tab.waitForTimeout(400)
      }
      await call.last().evaluate(e => { e.dataset.probe = "" })
    }
    // The drawer puts the focus in its search field a moment after it shows, and that ends a selection.
    const drawer = async () => {
      await tab.keyboard.press("ControlOrMeta+b")
      await el("#bw-quick-drawer :focus").waitFor()
    }
    const surfaces = [
      ["agent message", "/chat/triage-pm", null, ["#entries [data-entry=agent] p"], "See ont-ab12", true],
      ["linked thread", "/instances/sparebox/chat/triage-pm", mark, ["[data-probe]"], "", false],
      ["shown file", review, null, ["[data-file] code .l:nth-child(2)", "[data-file] code .l:nth-child(3)"], "lib/batch.ex:12-13", false],
      ["settings", "/settings", null, ["#main h1"], "", false],
      ["pull requests", "/prs", null, ["#main h1"], "", false],
      ["ticket", "/tickets/local/ont-ab12", null, ["#main h1"], "", false],
      ["ticket drawer", "/chat/triage-pm", drawer, ["#bw-quick-drawer h2"], "", false],
      ...(phone ? [["diff", review, async () => {
        await press("#diff-drawer-toggle")
        await hit(el("#diff-file-0"))
      }, ["#diff-lines-0-2 > :last-child", "#diff-lines-0-4 > :last-child"], "lib/schedule.ex:2-3", false]] : []),
    ]
    for (const [name, path, open, [from, to], label, quotes] of surfaces) {
      const say = why => failed.push(width + " " + name + ": " + why)
      try {
        await go(path)
        await open?.()
        await select(from, to)
        const said = await tab.evaluate(() => getSelection().toString().trim().split("\n")[0].trim())
        if (await quote.isVisible() !== quotes) say("Quote is " + (quotes ? "missing" : "there"))
        const clear = await bar.evaluate(e => {
          const b = e.getBoundingClientRect()
          return b.left >= 0 && b.right <= innerWidth && e.contains(document.elementFromPoint(b.left + b.width / 2, b.top + b.height / 2))
        })
        if (!clear) say("the bar is covered or off the page")
        await shot(name + " bar")
        await hit(comment)
        await el("#annotator-quote").waitFor()
        const words = await el("#annotator-quote").innerText()
        if (!words.includes(label) || !words.includes(said)) say("it holds " + JSON.stringify(words))
        if (!await bar.isHidden()) say("the bar stays")
        if (await el("#annotator-send").isEnabled()) say("Send is on with no comment")
        await tab.waitForFunction(() => document.activeElement?.id === "annotator-comment")
        await field.fill("Say why")
        if (!await el("#annotator-send").isEnabled()) say("Send is off")
        await shot(name)
        await tab.keyboard.press("Escape")
        await annotator.waitFor({state: "detached"})
      } catch (error) { say(error.message.split("\n")[0]) }
    }

    if (failed.length) break
    const say = why => failed.push(width + " comment: " + why)
    const clean = () => tab.evaluate(() => new Promise(done => { indexedDB.deleteDatabase("ontic-drawings").onsuccess = done }))
    await go("/instances/sparebox/chat/triage-pm")
    await clean()
    await mark()
    await select("[data-probe]")
    await hit(comment)
    await field.fill("Where is this " + width)
    await tab.waitForTimeout(600)
    await tab.reload()
    await el("#annotator-quote").waitFor()
    await tab.waitForFunction(() => document.querySelector("#annotator-comment").value.startsWith("Where is this"))
    await field.focus()
    await tab.keyboard.press("ControlOrMeta+Enter")
    await annotator.waitFor({state: "detached"})
    await el("#toast-info-text", {hasText: "Sent to sparebox"}).waitFor()
    if (!requests().some(r => r.startsWith("send ") && r.includes("/instances/sparebox/chat/triage-pm") && r.includes("> rm -rf") && r.includes("Where is this " + width))) say("the linked machine did not get the words")

    // Quote still goes to the composer, and a picked line to the annotator.
    await go("/chat/triage-pm")
    await select("#entries [data-entry=agent] p")
    await hit(quote)
    await el("#composer-chips [data-chip=quote]").waitFor()
    await go(review)
    await press("#diff-drawer-toggle")
    await hit(el("#diff-file-0"))
    if (phone) await hit(el("#diff-mode-select"))
    await hit(el("#diff-lines-0-3"))
    await el("#diff-comment-send").waitFor()
    await shot("diff pick")
    await hit(el("#diff-comment-send"))
    await el("#annotator-quote", {hasText: "lib/schedule.ex:2"}).waitFor()
    await shot("diff picked")
    await tab.keyboard.press("Escape")
    await annotator.waitFor({state: "detached"})
    if (!await el("#diff-sheet").isVisible()) say("the diff closed")
    await clean()
    await tab.close()
  }
  if (failed.length) throw Error(failed.join("\n"))
}
