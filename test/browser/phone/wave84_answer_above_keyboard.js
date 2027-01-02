// While the owner writes an answer on the phone, the field and Send as my answer stand together
// between the page's header and the keyboard, however many answers the card has, and the Update
// button waits until the keyboard is closed (ontic.attention.own_words).
async (page, {act}) => {
  await act("seed-long-answers")
  await act("update-on")
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const colorScheme of ["light", "dark"]) {
    const tab = await page.context().browser().newPage({storageState, viewport: {width: 390, height: 844}, hasTouch: true, isMobile: true, colorScheme, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const keyboard = height => tab.evaluate(height => {
      if (height) Object.defineProperty(visualViewport, "height", {configurable: true, value: height})
      else delete visualViewport.height
      visualViewport.dispatchEvent(new Event("resize"))
    }, height)
    const shot = name => tab.screenshot({path: proof + "/answer-keyboard-" + name + "-" + colorScheme + ".png"})
    // The row turns into the card once it is open.
    const card = tab.locator("#waiting-index > li", {hasText: /Disk space|The picture archive fills its disk/}).first()
    const field = card.locator(".o-own-words textarea"), send = card.locator("[data-send-words]")
    const bars = () => tab.locator("#phone-update-button, #tabbar").filter({visible: true}).count()
    // The field, and the button under it, whole between the header and the keyboard.
    const look = async (name, height, button) => {
      await tab.waitForTimeout(900)
      await shot(name)
      const say = what => misses.push(colorScheme + " " + name + " " + what)
      const header = await tab.locator("#main [data-band=top]").filter({visible: true}).first().boundingBox(), box = await field.boundingBox()
      const top = header.y + header.height
      if (box.y < top || box.y + box.height > height) say("the field is out of sight: " + JSON.stringify({top, height, box}))
      if (await bars()) say("the Update button or the tabs stand over the card")
      if (!button) return
      const under = await send.boundingBox()
      if (!under || under.y < top || under.y + under.height > height) say("Send as my answer is out of sight: " + JSON.stringify({top, height, under}))
    }
    try {
      await tab.goto(new URL("/", page.url()).href)
      await tab.locator("[data-phx-main].phx-connected").waitFor()
      await tab.locator("#phone-update-button").waitFor()
      // Home shows a page of what waits, and the checks before this one leave more.
      for (let n = 0; n < 8 && !(await card.count()); n++) {
        await tab.locator("#home-more-waiting").click()
        await tab.waitForTimeout(500)
      }
      if (!await field.count()) await card.locator("[id^=waiting-row-][id$=-open]").tap()
      await field.waitFor()
      if (await bars() !== 2) misses.push(colorScheme + " no Update button or no tabs at rest")
      await field.tap()
      await keyboard(460)
      await tab.locator("html[data-keyboard-open]").waitFor({state: "attached"})
      await look("empty", 460, false)
      await field.pressSequentially("Add the disk")
      await look("typed", 460, true)
      await field.pressSequentially("\nand keep the old pictures\nfor one more year\nthen ask me\nonce more")
      await look("lines", 460, true)
      // The row of suggestions over the keyboard takes room too.
      await keyboard(410)
      await look("lower", 410, true)
      // What they scroll to stays there.
      const main = tab.locator("#main")
      const there = await main.evaluate(el => { el.scrollTop += 300; return el.scrollTop })
      await tab.waitForTimeout(900)
      if (await main.evaluate(el => el.scrollTop) !== there) misses.push(colorScheme + " the page went back while they scrolled")
      await field.evaluate(el => el.blur())
      await keyboard(null)
      await tab.locator("html:not([data-keyboard-open])").waitFor({state: "attached"})
      await tab.waitForTimeout(300)
      await shot("closed")
      if (await bars() !== 2) misses.push(colorScheme + " the Update button or the tabs did not come back")
      await field.fill("")

      // In the workbench the field and the buttons are the foot of the card, which scrolls by itself.
      await tab.goto(new URL("/chat/storage-desk", page.url()).href)
      await tab.locator(".phx-connected #thread-top").waitFor()
      await tab.waitForTimeout(1200)
      await tab.locator("#workbench-toggle").tap()
      await tab.locator("#thread-workbench[data-state=open]").waitFor()
      await tab.waitForTimeout(500)
      const item = tab.locator("#workbench-stage .o-workbench-item:not([hidden])")
      if (!await item.count()) await tab.locator("#workbench-rows [data-item]", {hasText: "Disk space"}).tap()
      const words = item.locator(".o-own-words textarea")
      await words.tap()
      await keyboard(410)
      for (const [name, text] of [["bench-typed", "Add the disk"], ["bench-lines", "\nand keep the old pictures\nfor one more year\nthen ask me\nonce more"]]) {
        await words.pressSequentially(text)
        await tab.waitForTimeout(900)
        await shot(name)
        const at = await item.evaluate(item => {
          const box = el => { const r = el.getBoundingClientRect(); return [Math.round(r.top), Math.round(r.bottom)] }
          return {foot: box(item.querySelector("[data-card-foot]")), field: box(item.querySelector(".o-own-words textarea")), send: box(item.querySelector("[data-send-words]"))}
        })
        if (at.field[0] < at.foot[0] || at.send[1] > Math.min(410, at.foot[1])) misses.push(colorScheme + " " + name + " the field or Send as my answer is out of sight: " + JSON.stringify(at))
      }
      await words.fill("")
    } catch (error) {
      misses.push(colorScheme + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("failed").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
