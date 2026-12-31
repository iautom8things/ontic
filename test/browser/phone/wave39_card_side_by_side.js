// In full screen the questions about a card stand beside it once there is room for both, and under
// it with less. It is the same section, so the words typed there stay (ontic.attention.card_chat).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-side-by-side")
  const thread = new URL("/chat/print-room", page.url()).href
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [900, 800], [780, 800], [390, 844]]) {
    const phone = width === 390, beside = width >= 850, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({viewport: {width, height}, storageState, colorScheme, hasTouch: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    try {
      await tab.goto(thread)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await act("ask-workbench")
      await tab.locator("#entries section[data-marker][data-status=pending] > button").first().click()
      const item = tab.locator("#thread-workbench[data-state=open] .o-workbench-item:not([hidden])")
      const chat = item.locator("[data-card-chat]"), field = chat.locator("textarea[name=question]")
      await chat.getByRole("button", {name: "Ask about this"}).click()
      await field.fill("Which green is it?")
      const places = () => item.evaluate(node => {
        const of = el => { const {left, right, top, bottom} = el.getBoundingClientRect(); return {left, right, top, bottom} }
        const chat = node.querySelector("[data-card-chat]")
        return {card: of(node), chat: of(chat), write: of(chat.querySelector("[data-write]")), foot: of(node.querySelector("[id$=-controls]")),
          last: of(chat.querySelector("ol > li:last-child") || chat), band: of(node.querySelector("[data-card-foot]") || node.querySelector("[id$=-controls]")),
          stage: of(node.parentElement), wide: node.scrollWidth > node.clientWidth + 1 || chat.scrollWidth > chat.clientWidth + 1}
      })
      let is = await places()
      want(is.chat.left < is.card.right - 100, "beside the thread the questions stand in the card")
      await tab.evaluate(() => { window.field_ = document.querySelector(".o-workbench-item:not([hidden]) textarea[name=question]") })
      await tab.locator("#workbench-full").click()
      await tab.locator("#thread-workbench[data-fullscreen=true]").waitFor()
      await tab.waitForTimeout(400)
      want(await field.inputValue() === "Which green is it?" && await field.evaluate(node => node === window.field_), "the field was drawn anew")
      // The card keeps the questions of the widths before this one.
      const asked = await chat.locator("ol > li").count()
      for (let n = 0; n < 5; n++) {
        await field.fill("What does a batch of 50 change? " + n)
        await field.press("Control+Enter")
        await chat.locator("ol > li").nth(asked + n).getByText("halves the runs").waitFor()
      }
      await tab.waitForTimeout(300)
      is = await places()
      want(!is.wide, "something is wider than its place")
      // The newest answer and the field are in sight once it came, with no scroll.
      const end = beside ? is.write.top : is.band.top
      want(is.last.bottom <= end + 1, "the newest answer lies under what sticks: " + is.last.bottom + " > " + end)
      want(beside || is.write.bottom <= end + 1, "the field lies under the answer buttons: " + is.write.bottom + " > " + end)
      await tab.screenshot({path: proof + "/side-by-side-asked-" + at + ".png"})
      if (beside) {
        want(is.chat.left >= is.card.right - 1, "the questions are not beside the card: " + JSON.stringify(is))
        want(Math.abs(is.chat.top - is.stage.top) <= 1 && Math.abs(is.chat.bottom - is.stage.bottom) <= 1, "the questions do not take the whole height")
        want(is.write.bottom <= is.stage.bottom + 1 && is.foot.bottom <= is.stage.bottom + 1, "a field or the answers are out of sight")
        // Each scrolls by itself.
        await item.evaluate(node => node.scrollTo(0, 0))
        await chat.evaluate(node => node.scrollTo(0, node.scrollHeight))
        await item.evaluate(node => node.scrollTo(0, node.scrollHeight))
        const after = await places()
        want(Math.abs(after.chat.top - is.chat.top) <= 1, "the questions went with the card")
        await item.evaluate(node => node.scrollTo(0, 0))
        await chat.evaluate(node => node.scrollTo(0, 0))
        want(await item.evaluate(node => node.scrollTop) === 0, "the card went with the questions")
        const foot = await places()
        want(foot.write.bottom <= foot.stage.bottom + 1 && foot.foot.bottom <= foot.stage.bottom + 1, "the field or the answers left the bottom")
      } else want(is.chat.right <= is.card.right + 1 && is.chat.left < is.card.left + 40, "with less room the questions are not in the card")
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/side-by-side-" + at + ".png"})
      await chat.getByRole("button", {name: "Hide the questions"}).click()
      await tab.waitForTimeout(300)
      if (beside) want(await item.evaluate(node => {
        const stage = node.parentElement.getBoundingClientRect(), card = node.querySelector(":scope > section").getBoundingClientRect()
        return Math.abs((card.left - stage.left) - (stage.right - card.right)) <= 20
      }), "without questions the card is not in the middle")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n")[0])
      await tab.screenshot({path: proof + "/side-by-side-missed-" + at + ".png"}).catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
