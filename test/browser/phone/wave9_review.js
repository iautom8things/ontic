// The fixture supplies a worktree thread with two hunks and a sandboxed widget.
async page => {
  const storageState = await page.context().storageState()
  const proof = process.env.ONTIC_PROOF_DIR || await page.evaluate(() => window.__onticProofDir)
  const url = new URL("/chat/" + process.env.ONTIC_REVIEW_THREAD + "?diff=1", page.url())
  for (const width of [390, 1440]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, colorScheme,
      isMobile: phone, hasTouch: phone, viewport: {width, height: 844}})
    const check = (ok, what) => { if (!ok) throw Error(width + " " + colorScheme + " " + what) }
    const shot = name => tab.screenshot({animations: "disabled",
      path: proof + "/wave9-" + name + "-" + width + "-" + colorScheme + ".png"})
    const hit = selector => phone ? tab.tap(selector) : tab.click(selector)
    const settle = () => tab.evaluate(() => new Promise(resolve =>
      requestAnimationFrame(() => requestAnimationFrame(() => resolve()))))
    const scroll = () => tab.locator("#main").evaluate(el => el.scrollTop)
    try {
      await tab.goto(url.href)
      await tab.waitForSelector(".phx-connected #diff-file-0")
      if (phone) await tab.waitForSelector('#diff-mode-read[aria-checked="true"]')
      else check(!await tab.locator("#diff-mode").count(), "desktop has mode switch")
      await hit("#diff-file-0")
      const lines = tab.locator("#diff-lines-0")
      await lines.waitFor()
      await settle()
      for (const [kind, number] of [["del", "2"], ["add", "2"], ["ctx", "1"]]) {
        const gutters = await lines.locator('[data-kind="' + kind + '"]').first()
          .locator("[data-gutter]").evaluateAll(nodes => nodes.map(el =>
            ({number: el.textContent.trim(), width: el.getBoundingClientRect().width})).filter(g => g.width > 0))
        check(phone ? gutters.length === 1 && gutters[0].number === number && gutters[0].width <= 44
          : gutters.length === 2, kind + " gutters " + JSON.stringify(gutters))
      }
      if (phone) {
        check(!await lines.locator("button").count(), "Read contains buttons")
        check(await lines.locator('[data-kind="add"]').first().evaluate(el => {
          const text = el.lastElementChild
          const sel = getSelection()
          sel.selectAllChildren(text)
          const ok = getComputedStyle(text).userSelect !== "none" && sel.toString().includes("check_batch")
          sel.removeAllRanges()
          return ok
        }), "Read text cannot be selected")
      }
      await shot("diff-read")
      if (phone) {
        await hit("#diff-mode-select")
        await lines.locator("button").first().waitFor()
        check(await lines.evaluate(el => [...el.children].every(row =>
          row.matches("button") && row.getBoundingClientRect().height >= 44)), "short tap target")
      }
      await hit("#diff-lines-0-4")
      await tab.waitForSelector("#diff-comment")
      await hit("#diff-lines-0-7")
      await tab.waitForSelector('#diff-lines-0-7[aria-current="true"]')
      await tab.waitForSelector("#diff-comment")
      check(await lines.locator('[aria-current="true"]').count() === 4, "wrong selection")
      await shot("diff-select")
      await hit("#diff-comment")
      await tab.locator('[id^="chip-diff_line-"]').filter({hasText: "schedule.ex:3-6"}).waitFor({state:"attached"})
      if (phone) await hit("#diff-mode-read")
      await tab.locator("#diff-body").evaluate(el => { el.scrollTop = 2000 })
      await settle()
      check(await tab.locator("#diff-body").evaluate(el => el.scrollTop >= 2000 &&
        Math.abs(el.querySelector("#diff-file-0").getBoundingClientRect().top -
          el.getBoundingClientRect().top) <= 1 && el.scrollWidth <= el.clientWidth), "file moved or overflowed")
      for (const [id, index] of [["next", 1], ["prev", 0]]) {
        await hit("#diff-" + id + "-0")
        await settle()
        const offset = await lines.locator('[data-kind="hunk"]').nth(index).evaluate(el =>
          el.getBoundingClientRect().top - document.querySelector("[data-file-head]").getBoundingClientRect().bottom)
        check(Math.abs(offset) <= 1, id + " hunk missed by " + offset)
        if (index) await shot("diff-hunk")
      }
      await hit("#diff-close")
      await tab.waitForSelector("#diff-body", {state: "detached"})
      const widget = tab.locator("#entries [data-widget]")
      const frame = widget.frameLocator("iframe")
      const slider = frame.locator('input[type="range"]')
      const field = frame.locator('input[type="text"]')
      await widget.scrollIntoViewIfNeeded()
      await field.fill("Weekdays")
      await slider.press("ArrowRight")
      await settle()
      await widget.evaluate(el => {
        window.reviewFrame = el.querySelector("iframe")
        window.reviewLoads = 0
        window.reviewFrame.addEventListener("load", () => window.reviewLoads++)
      })
      // Playwright scrolls to what it clicks, and in WebKit further. That is no scroll of the page's.
      await tab.locator('[data-widget-act="expand"]').click({trial: true})
      await settle()
      const before = await scroll()
      const intact = async () => {
        await settle()
        check(await widget.evaluate(el => window.reviewLoads === 0 &&
          el.querySelectorAll("iframe").length === 1 && el.querySelector("iframe") === window.reviewFrame),
          "widget frame changed or reloaded")
        check(await field.inputValue() === "Weekdays" && await slider.inputValue() === "26", "lost input")
        check(before > 0 && await scroll() === before, "thread scrolled from " + before + " to " + await scroll())
      }
      const checkInline = async () => {
        check(!await widget.locator('dialog[open], [role="dialog"], [aria-modal]').count(),
          "inline widget still exposes a dialog")
        check(await tab.evaluate(() => {
          const back = document.querySelector('[data-history="back"]')
          const disabled = back.disabled
          let clicks = 0
          const count = e => { e.stopImmediatePropagation(); clicks++ }
          back.disabled = false
          back.addEventListener("click", count, true)
          try {
            window.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowLeft", altKey: true}))
            window.dispatchEvent(new CustomEvent("ontic:menu", {detail: "back"}))
            return clicks === 2
          } finally {
            back.removeEventListener("click", count, true)
            back.disabled = disabled
          }
        }), "inline widget blocked Back")
      }
      await checkInline()
      await shot("widget-inline")
      const expand = '[data-widget-act="expand"]'
      for (const escape of [true, false]) {
        await hit(expand)
        // On the desk it opens beside the chat first, and Expand there fills the screen.
        if (!phone) {
          await tab.waitForSelector("html[data-side]")
          check(await tab.locator("[data-side-grip]:visible").count() === 1, "not only the panel has a handle")
          check(await field.inputValue() === "Weekdays" && await widget.evaluate(() => window.reviewLoads === 0), "the panel reloaded the widget")
          await hit(expand)
        }
        await widget.locator("dialog:modal").waitFor()
        check(await field.inputValue() === "Weekdays" && await widget.evaluate(() => window.reviewLoads === 0), "full screen reloaded the widget")
        check((await widget.locator("iframe").boundingBox()).height > 600, "widget stayed small")
        if (escape) {
          await shot("widget-expanded")
          await tab.keyboard.press("Escape")
        } else await hit('[data-widget-act="collapse"]')
        await widget.locator("dialog:modal").waitFor({state: "detached"})
        if (!phone) {
          await tab.keyboard.press("Escape")
          await tab.waitForSelector("html:not([data-side])")
          await tab.waitForTimeout(500)
        }
        check(await tab.locator(expand).evaluate(el => el === document.activeElement), "lost Expand focus")
        await intact()
        await checkInline()
      }

      // A file opens by its bar, whole: beside the chat on the desk, over the screen on the phone.
      const shown = tab.locator("figure.md-code[data-file]")
      await shown.locator("[data-path]").click()
      if (!phone) {
        await tab.waitForSelector("html[data-side]")
        await shown.locator("[data-side-open]").click()
      }
      await tab.locator('.o-side[data-side="full"]').waitFor()
      await tab.waitForTimeout(400)
      const filled = await shown.boundingBox(), screen = tab.viewportSize()
      check(filled.width === screen.width && filled.height === screen.height, "a file did not fill the screen", filled)
      await tab.keyboard.press("Escape")
      if (!phone) {
        await tab.locator('.o-side[data-side=""]').waitFor()
        await tab.keyboard.press("Escape")
      }
      await tab.locator(".o-side[data-side]").waitFor({state: "detached"})

      await tab.goto(new URL("?artifacts=1", url).href)
      const drawer = tab.locator('#artifacts-sheet[data-state="open"]')
      await drawer.locator('[data-provider="widget"] [id^="artifact-pick-"]').click()
      if (!phone) {
        // It stands in the chat, so the same live widget opens on the right and the list waits.
        const live = tab.locator('.o-side[data-side=""] > [data-widget]')
        await live.frameLocator("iframe").locator('input[type="text"]').fill("Weekends")
        check(!await drawer.isVisible(), "the list stands beside the panel")
        await live.locator('[data-side-act="close"]').click()
        await tab.waitForSelector("html:not([data-side])")
        check(await drawer.isVisible() && await live.count() === 0, "the list did not come back")
        continue
      }
      const preview = drawer.locator("#artifacts-preview [data-widget]")
      const input = preview.frameLocator("iframe").locator('input[type="text"]')
      await input.fill("Weekends")
      await preview.locator(expand).click()
      await preview.locator('dialog:modal[role="dialog"][aria-modal="true"]').waitFor()
      await tab.keyboard.press("Escape")
      await preview.locator(expand + ":focus").waitFor()
      check(await drawer.isVisible() && await input.inputValue() === "Weekends", "Escape lost drawer state")
      await tab.keyboard.press("Escape")
      await drawer.waitFor({state: "detached"})
    } finally { await tab.close() }
  }
}
