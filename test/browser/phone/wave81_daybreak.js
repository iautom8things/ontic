// Codex's Daybreak (ontic.web.threads.req.daybreak): the mark in the model picker and the toggle
// beside Fast, which fit the composer alone, beside two cards and on the phone.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  for (const look of ["dark", "light"]) for (const width of [1440, 390, 320]) {
    await act("seed-daybreak")
    const phone = width < 760, at = width + "-" + look
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height: phone ? 844 : 900},
      colorScheme: look, hasTouch: phone, isMobile: phone, deviceScaleFactor: 2})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    // A login's row has the value of its model, so the first one is the model's.
    const el = selector => tab.locator(selector).first()
    const shot = name => tab.screenshot({path: proof + "/daybreak-" + name + "-" + at + ".png"})
    const press = selector => phone ? el(selector).tap() : el(selector).click()
    const box = phone ? "#composer-model-sheet" : "#composer-model-picker-menu"
    const model = id => box + " [data-value='codex:work:" + id + "']"
    // The older models stand on a page of the menu, and fold in the sheet.
    const open = async () => {
      await press("#composer-model-picker-button")
      await el(model("gpt-6.2-sol")).waitFor()
    }
    const older = () => press(phone ? box + " [id^=composer-older-][aria-expanded]" : "#composer-model-picker-older")
    const row = async what => {
      const wrong = await el("#composer").evaluate(card => {
        const edge = card.getBoundingClientRect(), out = []
        const seen = [...card.querySelectorAll("button, #composer-switch > *")].filter(b => b.checkVisibility({visibilityProperty: true}) && !b.closest("[role=menu]"))
        const buttons = seen.filter(b => b.tagName === "BUTTON").map(b => [b.id || b.ariaLabel, b.getBoundingClientRect(), b])
        for (const [name, a, b] of buttons) {
          if (a.left < edge.left - 1 || a.right > edge.right + 1) out.push(name + " stands outside")
          if (b.scrollWidth > b.clientWidth + 1) out.push(name + " is cut by " + (b.scrollWidth - b.clientWidth))
          for (const [other, c] of buttons) if (name < other && a.left < c.right - 1 && c.left < a.right - 1 && a.top < c.bottom - 1 && c.top < a.bottom - 1) out.push(name + " lies on " + other)
        }
        return out
      })
      want(!wrong.length, what + ": " + wrong.join(", "))
    }
    try {
      await tab.goto(new URL("/threads", page.url()).href)
      const link = el("#main a[data-thread-row]:has-text('Check the harbour locks')")
      await link.waitFor()
      await tab.goto(new URL(await link.getAttribute("href"), page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      want(!await tab.locator("#composer-daybreak").count(), "a model without Daybreak has the toggle")

      await open()
      want(!await tab.locator(model("gpt-6.2-sol") + " [data-daybreak-glyph]").count(), "a model without Daybreak wears the mark")
      await older()
      await el(model("gpt-6-sol") + " [data-daybreak-glyph]").waitFor()
      await tab.waitForTimeout(500)
      await shot("picker")
      await press(model("gpt-6-sol"))

      await el("#composer-daybreak[aria-pressed=false]").waitFor()
      await tab.waitForTimeout(500)
      await row("off")
      await shot("off")
      await press("#composer-daybreak")
      await el("#composer-daybreak[aria-pressed=true]").waitFor()
      const hit = await el("#composer-daybreak").boundingBox()
      want(!phone || hit.width >= 24, "the toggle is " + hit.width + " px wide")
      await tab.waitForTimeout(500)
      await row("on")
      await shot("on")

      if (!phone) {
        if (!await el("#thread-workbench[data-state=open]").count()) await press("#workbench-toggle")
        await el("#thread-workbench[data-state=open]").waitFor()
        await press("#workbench-cards")
        await el("#thread-inspector, #evidence-drawer").waitFor()
        await tab.waitForTimeout(900)
        want(await tab.evaluate(() => "pair" in document.documentElement.dataset), "there are not two cards")
        await row("beside two cards")
        const name = await el("#composer-model-picker-button > [data-switch-word]").boundingBox()
        want(name.width >= 48, "the model's name has " + name.width + " px beside two cards")
        await shot("paired")
      }

      await open()
      await press(model("gpt-6.2-sol"))
      await el("#composer-daybreak").waitFor({state: "detached"})
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await shot("miss").catch(() => {})
    } finally { await context.close() }
  }
  await act("drop-daybreak")
  if (misses.length) throw Error(misses.join(" | "))
}
