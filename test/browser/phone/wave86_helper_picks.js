// A helper's composer has a thread's pickers (ontic.web.threads.req.helper_switch): the model, the
// effort and Daybreak fit beside Run free, here and on a linked machine, and a pick in the middle
// of a turn says that it waits.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  const helper = "01a2c000-0000-7000-8000-000000000085"
  const pages = {here: "/chat/" + helper, linked: "/instances/sparebox/chat/" + helper}
  for (const look of ["dark", "light"]) for (const width of [1440, 390, 340]) for (const [where, path] of Object.entries(pages)) {
    await act("seed-helper-picks")
    const phone = width < 760, at = [where, width, look].join("-")
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height: phone ? 844 : 900},
      colorScheme: look, hasTouch: phone, isMobile: phone, deviceScaleFactor: 2})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const el = selector => tab.locator(selector).first()
    const shot = name => tab.screenshot({path: proof + "/helper-picks-" + name + "-" + at + ".png"})
    const press = selector => phone ? el(selector).tap() : el(selector).click()
    const box = phone ? "#composer-model-sheet" : "#composer-model-picker-menu"
    const fits = async what => {
      const wrong = await el("#composer").evaluate(card => {
        const edge = card.getBoundingClientRect(), out = []
        const buttons = [...card.querySelectorAll("button")].filter(b => b.checkVisibility({visibilityProperty: true}) && !b.closest("[role=menu]"))
          .map(b => [b.id || b.ariaLabel, b.getBoundingClientRect(), b])
        for (const [name, a, b] of buttons) {
          if (a.left < edge.left - 1 || a.right > edge.right + 1) out.push(name + " stands outside")
          if (b.scrollWidth > b.clientWidth + 1) out.push(name + " is cut by " + (b.scrollWidth - b.clientWidth))
          for (const [other, c] of buttons) if (name < other && a.left < c.right - 1 && c.left < a.right - 1 && a.top < c.bottom - 1 && c.top < a.bottom - 1) out.push(name + " lies on " + other)
        }
        if (document.documentElement.scrollWidth > innerWidth) out.push("the page scrolls sideways")
        return out
      })
      want(!wrong.length, what + ": " + wrong.join(", "))
    }
    try {
      await tab.goto(new URL(path, page.url()).href)
      await el("#composer-daybreak[aria-pressed=false]").waitFor()
      await el("#composer-effort-picker-button").waitFor()
      await tab.waitForTimeout(700)
      want(!await tab.locator("#composer-fast").count(), "a helper has Fast")
      if (phone) {
        want(!await el("#permission-switch").isVisible(), "Run free left More")
      } else want(await el("#permission-switch").isVisible(), "Run free is gone")
      await fits("at rest")
      await shot("rest")

      await press("#composer-model-picker-button")
      await el(box + " [data-value='codex:personal:gpt-6-sol']").waitFor()
      want((await el(box).innerText()).includes("Applies on the next turn."), "the menu does not say when a pick counts")
      want(!await tab.locator(box + " [data-value^='claude:']").count(), "another login is offered")
      await tab.waitForTimeout(500)
      await shot("menu")
      // The linked machine of the probes takes no pick. Its own tests have that.
      if (where === "linked") continue
      await press(box + " [data-value='codex:personal:gpt-6.2-sol']")
      await el("#composer-switching:has-text('GPT-6.2 Sol')").waitFor()
      want(!await tab.locator("#composer-daybreak").count(), "a model without Daybreak has the toggle")
      await tab.waitForTimeout(500)
      await fits("while a pick waits")
      await shot("waits")

      if (!phone) {
        if (!await el("#thread-workbench[data-state=open]").count()) await press("#workbench-toggle")
        await el("#thread-workbench[data-state=open]").waitFor()
        if (!await tab.evaluate(() => "pair" in document.documentElement.dataset)) await press("#workbench-cards")
        await tab.waitForTimeout(900)
        want(await tab.evaluate(() => "pair" in document.documentElement.dataset), "there are not two cards")
        await fits("beside two cards")
        await shot("paired")
      }
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await shot("miss").catch(() => {})
    } finally { await context.close() }
  }
  await act("drop-daybreak")
  if (misses.length) throw Error(misses.join(" | "))
}
