// Run with playwright-cli run-code at 1440 px in a local thread that has a
// prompt of the owner and a reply. A reload restores the original entries.
async page => {
  const rail = page.locator("#thread-rail"), marks = rail.locator("[data-marks] > i")
  const track = rail.locator("[data-track]"), card = rail.locator("[data-peek]"), number = rail.locator("[data-earlier-turns]")
  const same = (what, is, want) => { if (is !== want) throw new Error(`${what}: ${is}, not ${want}`) }
  // n turns, a switch in the middle, a card that waits at the end, and deliveries that get no mark.
  const fill = (n, before) => page.evaluate(([n, before]) => {
    const entries = document.getElementById("entries")
    const row = kind => entries.querySelector(`:scope > * > [data-entry=${kind}]`).parentElement
    window.railRows ||= [row("you").cloneNode(true), row("agent").cloneNode(true)]
    const rows = [], add = html => { const el = document.createElement("div"); el.innerHTML = html; rows.push(el) }
    for (let i = 0; i < n; i++) {
      for (const [kind, proto] of [["you", window.railRows[0]], ["agent", window.railRows[1]]]) {
        const copy = proto.cloneNode(true)
        copy.querySelectorAll("[id]").forEach(el => el.removeAttribute("id"))
        copy.id = `rail-${kind}-${i}`
        const text = copy.querySelector(kind === "you" ? "[data-bubble]" : ".md-prose")
        text.textContent = (kind === "you" ? "Question " : "Answer ") + i
        rows.push(copy)
      }
      add('<div data-entry="sent"><p data-sent-body>A worker is done</p></div>')
      if (n > 5 && i === n >> 1) add('<div data-entry="switch-divider" data-label="Codex" data-harness="codex"></div>')
    }
    if (n > 5) add('<section id="rail-hold" tabindex="-1" data-pill="Approve" data-status="pending">Approve</section>')
    document.getElementById("show-earlier")?.parentElement.remove()
    document.getElementById("thread-body").dataset.earlierTurns = before
    entries.replaceChildren(...rows)
  }, [n, before])
  const scroll = share => page.evaluate(share => { const m = document.getElementById("main"); m.scrollTop = share * (m.scrollHeight - m.clientHeight) }, share)
  try {
    await page.locator("#entries [data-entry=agent]").first().waitFor()
    for (const [n, before] of [[5, 0], [80, 0], [500, 0], [30, 470]]) {
      await fill(n, before)
      await page.mouse.move(1400, 450)
      await scroll(0.5)
      await track.waitFor()
      await page.waitForTimeout(400)
      const count = await marks.count(), box = await track.boundingBox()
      if (count > 22 || box.height > 200) throw new Error(`${n} turns: ${count} marks over ${box.height} px`)
      same("waiting cards", await marks.locator("xpath=self::*[@data-kind='hold']").count(), n > 5 ? 1 : 0)
      const here = await page.evaluate(() => document.querySelector("#thread-rail [data-current]") !== null)
      same("a turn in view", here, true)
      if (n > 5) {
        const name = await number.getAttribute("aria-label")
        if (!/^Show \d+ earlier turns$/.test(name) || parseInt(name.slice(5)) < before) throw new Error("Wrong number: " + name)
      } else same("a number over 5 turns", await number.isVisible(), false)

      // What the card names is what a click opens, near and far.
      for (const from of [-30, 20]) {
        const {x, y, height} = await track.boundingBox(), at = y + height / 2 + from
        await page.mouse.move(x + 14, at - 3)
        await page.mouse.move(x + 14, at, {steps: 3})
        await page.waitForTimeout(250)
        const title = (await card.locator("[data-slot=title]").innerText()).trim()
        same("marks under the pointer", await rail.locator("[data-hot]").count(), 1)
        if (title.startsWith("Question")) same("the answer", (await card.locator("[data-slot=text]").innerText()).trim(), title.replace("Question", "Answer"))
        await page.mouse.down()
        await page.mouse.up()
        await page.waitForFunction(title => document.activeElement?.textContent.includes(title), title)
        await page.mouse.move(1400, 450)
        await card.waitFor({state: "hidden"})
      }
    }

    // The first rows leave a long page, and the turns that stay keep their numbers.
    await scroll(1)
    await page.waitForTimeout(300)
    const last = await number.getAttribute("aria-label")
    await page.evaluate(() => { for (const el of [...document.getElementById("entries").children].slice(0, 30)) el.remove() })
    await page.waitForTimeout(300)
    same("the number after rows left", await number.getAttribute("aria-label"), last)

    // The jump menu holds the same turns.
    await page.locator("#thread-more-toggle").click()
    await page.locator("#turn-index-toggle").click()
    const rows = page.locator("#turn-index-rows button[data-i]:not([data-i=earlier])")
    await rows.first().waitFor()
    same("rows for the last turn", await page.locator("#turn-index-rows [data-last]").count(), 1)
    same("rows for deliveries", await rows.filter({hasText: "A worker is done"}).count(), 0)
  } finally {
    await page.reload()
  }
}
