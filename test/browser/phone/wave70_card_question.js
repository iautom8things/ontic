// On the phone the answers of a card never take the room of its question
// (ontic.web.threads.req.workbench): a tall foot scrolls along at the question's end, a low one stays.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-answered-there")
  await act("ask-long-question")

  for (const [width, height] of [[390, 844], [390, 664], [360, 740], [1440, 900]]) {
    const phone = width < 760
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, hasTouch: phone})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    let at = ""
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const el = (selector, opts) => tab.locator(selector, opts)
    const shot = name => tab.screenshot({path: proof + "/card-question-" + name + "-" + at + ".png"})
    const item = "#workbench-stage .o-workbench-item:not([hidden])"
    // How much of the card below its head the question has, and whether its answers are in sight.
    const now = () => tab.evaluate(item => {
      const card = document.querySelector(item), box = card.getBoundingClientRect()
      const foot = card.querySelector("[data-card-foot]").getBoundingClientRect()
      const head = card.querySelector("[id$=-tray]").offsetHeight
      const text = Math.min(foot.top, box.bottom) - box.top - head
      return {share: text / (box.height - head), foot: foot.height, whole: foot.bottom <= box.bottom + 1, top: card.scrollTop, more: card.scrollHeight - card.clientHeight}
    }, item)
    const open = async topic => {
      if (await el("#workbench-back").count()) await el("#workbench-back").click()
      await el("#workbench-rows [data-item]", {hasText: topic}).click()
      await el(item, {hasText: topic}).waitFor()
      await tab.waitForTimeout(600)
    }
    try {
      for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
        at = where + "-" + width + "x" + height
        await tab.goto(new URL(path, page.url()).href)
        await el(".phx-connected #thread-top").waitFor()
        await tab.waitForTimeout(1200)
        if (phone) await el("#workbench-toggle").tap()
        await el("#thread-workbench[data-state=open]").waitFor()
        await tab.waitForTimeout(500)

        await open("The sample for Friday")
        const three = await now()
        await shot("three")
        if (!phone) { want(three.whole, "the answers left the sight on the desk"); continue }
        want(three.share >= 0.5, "the question has " + three.share.toFixed(2) + " of its card")
        // The end of the question leads to the answers.
        await el(item).evaluate(card => card.scrollTo(0, card.scrollHeight))
        await tab.waitForTimeout(200)
        want((await now()).whole, "its end does not show the answers")
        await shot("end")
        // A note makes the foot grow. What they write in stays under their finger.
        await el(item + " textarea[name=words]").tap()
        await tab.keyboard.type("One\nTwo\nThree\nFour")
        await tab.waitForTimeout(300)
        want(await el(item + " textarea[name=words]").evaluate(field => {
          const a = field.getBoundingClientRect(), b = field.closest(".o-workbench-item").getBoundingClientRect()
          return a.top >= b.top - 1 && a.bottom <= b.bottom + 1
        }), "the field they write in left the sight")
        await tab.keyboard.press("ControlOrMeta+a")
        await tab.keyboard.press("Delete")

        await open("Read the new invoice")
        const one = await now()
        await shot("one")
        want(one.share >= 0.5, "with one answer the question has " + one.share.toFixed(2) + " of its card")
        if (height === 844) want(one.whole, "a low foot is out of sight")
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw new Error(misses.join("; "))
}
