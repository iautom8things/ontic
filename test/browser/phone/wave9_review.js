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
      // In the thread a widget is a card. It opens in the workbench and runs on while that is closed.
      const card = tab.locator("#entries section[data-marker^=part-]").first()
      const frames = "#workbench-frames [data-frame]:not([data-parked]) iframe"
      const open = "#thread-workbench[data-state=open]"
      // Beside the text it stays open, and its list takes the widget's place.
      const closed = async () => await tab.locator("#workbench-close").count()
        ? tab.waitForSelector("#thread-workbench[data-state=closed]", {state: "attached"})
        : tab.locator("#workbench-list:visible").waitFor()
      const shut = async () => await tab.locator("#workbench-close").count() ? tab.locator("#workbench-close").click() : tab.locator("#workbench-back").click()
      const field = tab.frameLocator(frames).locator('input[type="text"]')
      const slider = tab.frameLocator(frames).locator('input[type="range"]')
      await card.scrollIntoViewIfNeeded()
      check(!await tab.locator("#entries iframe").count(), "a widget runs in the thread")
      await shot("widget-card")
      await card.locator("button").click()
      await field.fill("Weekdays")
      await slider.press("ArrowRight")
      await settle()
      await tab.evaluate(frames => {
        window.reviewLoads = 0
        document.querySelector(frames).addEventListener("load", () => window.reviewLoads++)
      }, frames)
      check((await tab.locator(frames).boundingBox()).height > 400, "widget stayed small")
      await shot("widget-open")
      for (const escape of [true, false]) {
        if (escape) {
          await tab.locator("#thread-workbench").focus()
          for (let n = 0; n < 3 && await tab.locator(open + (phone ? "" : " #workbench-widget")).count(); n++) {
            await tab.keyboard.press("Escape")
            await settle()
          }
        } else await shut()
        await closed()
        await card.locator("button").click()
        await tab.locator(open + " #workbench-widget").waitFor()
        check(await field.inputValue() === "Weekdays" && await slider.inputValue() === "26" &&
          await tab.evaluate(() => window.reviewLoads === 0), "the widget began again")
      }
      await shut()
      await closed()

      // A file opens beside the chat, whole.
      await tab.locator("#entries figure.md-code[data-file] [aria-controls=thread-workbench]").first().click()
      await tab.locator(open + " #workbench-file code").waitFor()
      await shot("file-open")
      await shut()
      await closed()

      await tab.goto(new URL("?artifacts=1", url).href)
      const drawer = tab.locator('#artifacts-sheet[data-state="open"]')
      await drawer.locator('[data-provider="widget"] [id^="artifact-pick-"]').click()
      // It stands in the chat, so it opens in the workbench.
      await tab.locator(open + " #workbench-widget").waitFor()
      await field.fill("Weekends")
      check(!await drawer.isVisible(), "the list stands beside the workbench")
      await shut()
      await closed()
    } finally { await tab.close() }
  }
}
