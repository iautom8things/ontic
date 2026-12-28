// Run with playwright-cli run-code at 1440 px in a local thread with
// peer, system and human prompts plus a helper answer and council result.
// Reload restores the original entries.
async page => {
  const rail = page.locator("#thread-rail [data-track]")
  const ticks = rail.locator("[data-i]")
  const rows = page.locator("#turn-index-rows button[data-i]:not([data-i=earlier]):not([data-i=last])")
  try {
    await page.locator("#entries [data-entry=sent]").first().waitFor()
    const checkPreview = async (item, {author, at, preview, mark}) => {
      const glyph = item.locator("[data-slot=mark] [data-mark]")
      if (!await glyph.isVisible() || await glyph.getAttribute("data-mark") !== mark)
        throw new Error("Missing or wrong sender mark for " + author)
      const text = await item.innerText()
      if (!author || !at || !preview || !text.includes(author) || !text.includes(preview) ||
          await item.locator("[data-slot=at]").innerText() !== at)
        throw new Error("Missing sender, time or preview for " + author)
    }
    const card = page.locator("#thread-rail [data-peek]")
    const outcomes = []
    for (const kind of ["answered", "council"]) {
      const el = await page.locator(`#entries [data-entry=system][data-helper=${kind}]`).first().elementHandle()
      const expected = await el.evaluate(el => {
        const {author, stamp: at, preview} = el.dataset
        return {author, at, preview, mark: el.querySelector("[data-mark]").dataset.mark}
      })
      outcomes.push({kind, row: await el.evaluateHandle(el => el.parentElement), expected})
    }
    const toggle = page.locator("#turn-index-toggle")
    await toggle.click()
    for (const {expected} of outcomes) {
      await checkPreview(rows.filter({hasText: expected.preview}).first(), expected)
    }
    await page.keyboard.press("Escape")

    for (const {kind, row, expected} of outcomes) {
      // Reinsert the server's row as a stream append, leaving the hook mounted.
      await page.evaluate(() => {
        const entries = document.getElementById("entries")
        const human = entries.querySelector("[data-entry=you]").parentElement
        const notice = document.createElement("div")
        notice.innerHTML = '<p data-entry="system">Session restarted</p>'
        notice.style.minHeight = "200vh"
        entries.replaceChildren(human, notice)
      })
      await rail.waitFor({state: "hidden"})
      await page.evaluate(row => document.getElementById("entries").append(row), row)
      await rail.waitFor()
      if (await ticks.count() !== 2) throw new Error("Expected one prompt and one " + kind)
      await ticks.nth(1).hover()
      await card.waitFor()
      await checkPreview(card, expected)
      const edges = await ticks.locator("i").evaluateAll(els => els.map(el => el.getBoundingClientRect().left))
      if (edges[0] !== edges[1]) throw new Error("Tick edges do not align")
      await toggle.click()
      if (await rows.count() !== 2) throw new Error("Unexpected notice in the index")
      await checkPreview(rows.nth(1), expected)
      await rows.nth(1).click()
      await page.waitForFunction(kind => document.activeElement.querySelector(`[data-helper=${kind}]`), kind)
    }
    await page.reload()
    await page.locator("#entries [data-entry=sent]").first().waitFor()
    const deliveries = await page.evaluate(() => {
      const entries = document.getElementById("entries")
      const prompts = ["[data-sender=peer]", "[data-sender=system]", "[data-entry=you]"]
        .map(selector => entries.querySelector(selector).parentElement)
      const copies = Array.from({length: 101}, (_, i) => {
        const copy = prompts[i === 49 ? 2 : i % 2].cloneNode(true)
        copy.id = "rail-test-" + i
        copy.querySelectorAll("[id]").forEach(el => el.removeAttribute("id"))
        return copy
      })
      copies[100].querySelector("[data-entry=sent]").removeAttribute("data-author")
      const divider = document.createElement("div")
      divider.innerHTML = '<div data-entry="switch-divider" data-label="Codex" data-harness="codex"></div>'
      const hold = document.createElement("div")
      hold.innerHTML = '<section id="rail-test-hold" data-pill="Approve" data-status="pending"></section>'
      entries.replaceChildren(...copies, divider, hold)

      return copies.slice(0, 2).map(row => {
        const sent = row.querySelector("[data-entry=sent]")
        const text = sent.querySelector("[data-sent-body]").textContent.replace(/\s+/g, " ").trim()
        const mark = sent.querySelector("summary [data-mark]").dataset.mark
        return {author: sent.dataset.author, at: sent.dataset.stamp, preview: text.slice(0, 40), mark}
      })
    })
    await rail.waitFor()
    await ticks.nth(79).waitFor()
    if (await ticks.count() !== 80) throw new Error("Expected exactly 80 ticks")
    for (const kind of ["you", "switch", "hold"]) {
      if (await ticks.locator(`[data-kind=${kind}]`).count() !== 1)
        throw new Error("Missing tick for " + kind)
    }

    for (const [i, delivery] of deliveries.entries()) {
      await rail.locator(`[data-i="${i}"]`).hover()
      await card.waitFor()
      await checkPreview(card, delivery)
    }

    await rail.locator('[data-i="100"]').hover()
    await card.waitFor()
    if (await card.locator("[data-slot=title]").innerText() !== "Ontic")
      throw new Error("Missing author must not look like a pending hold")
    await toggle.click()
    await rows.nth(102).waitFor()
    if (await rows.count() !== 103 || await rows.locator("[data-mark]").count() !== 100)
      throw new Error("The jump menu must include every delivery with its sender mark")
    for (const [i, delivery] of deliveries.entries()) await checkPreview(rows.nth(i), delivery)
    if (!(await rows.nth(100).innerText()).includes("Ontic")) throw new Error("Missing neutral author")
    await rows.nth(33).click()
    await page.waitForFunction(() => document.activeElement.id === "rail-test-33")

    await page.evaluate(() => {
      const entries = document.getElementById("entries")
      const first = entries.firstElementChild
      first.style.minHeight = "200vh"
      entries.replaceChildren(first)
    })
    await rail.waitFor({state: "hidden"})
    await toggle.click()
    if (await rows.count() !== 1) throw new Error("A lone prompt still belongs in the jump menu")
  } finally {
    await page.reload()
  }
}
