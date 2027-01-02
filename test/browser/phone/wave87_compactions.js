// The compactions of a thread (ontic.web.threads.req.compactions): the chip in the workbench, the list in
// Logs and the summary in its place, with two cards beside each other and on the phone. A card clips
// what is wider than it, so each box is measured. Back and Escape give focus to what opened it.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-compactions")
  const id = n => "01a2c000-0000-7000-8000-00000000086" + n
  const row = n => '[id="compaction-g-1:' + n + '"]'

  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) for (const linked of width === 1440 ? [false, true] : [false]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, isMobile: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    const at = [linked ? "linked" : "here", width, colorScheme].join("-")
    const el = selector => tab.locator(selector)
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const shot = name => tab.screenshot({path: proof + "/compactions-" + name + "-" + at + ".png"})
    const open = async (n, query) => {
      await tab.goto(new URL((linked ? "/instances/sparebox" : "") + "/chat/" + id(n) + query, page.url()).href)
      await el(".phx-connected #thread").waitFor()
    }
    const context = async () => {
      await tab.evaluate(() => liveSocket.execJS(document.getElementById("thread"), JSON.stringify([["push", {event: "inspect_tab", value: {tab: "context"}}]])))
      await el("#context-compactions").waitFor()
      await tab.waitForTimeout(500)
    }
    const fits = async (part, card) => {
      const wide = await el(part).evaluate((part, card) => {
        const edge = part.closest(card).getBoundingClientRect()
        return [part, ...part.querySelectorAll("*")].filter(el => {
          const box = el.getBoundingClientRect()
          return box.width > 0 && (box.right > edge.right || box.left < edge.left || (!el.childElementCount && box.width > 1 && el.scrollWidth > el.clientWidth + 1 && getComputedStyle(el).display !== "inline"))
        }).map(el => el.id || el.tagName + " " + el.textContent.trim().slice(0, 30))
      }, card)
      want(!wide.length, part + " passes " + card + ": " + wide.slice(0, 5).join(", "))
    }
    // A control can be drawn smaller and take a tap around it.
    const taps = async selector => {
      if (!phone) return
      const tall = await el(selector).evaluateAll(all => all.map(el => Math.max(el.getBoundingClientRect().height, parseFloat(getComputedStyle(el, "::after").height) || 0)))
      want(tall.length && tall.every(n => n >= 44), selector + " takes a tap of " + tall.join(", ") + " px")
    }
    const focused = async (selector, what) => {
      await tab.waitForFunction(selector => document.activeElement?.matches(selector), selector, {timeout: 3000})
        .catch(async () => want(false, what + " leaves focus on " + await tab.evaluate(() => document.activeElement?.id || document.activeElement?.tagName)))
    }
    try {
      // The page itself reads no transcript, so there is no chip before somebody looks.
      await open(0, "?workbench=all")
      await el("#thread-workbench[data-state=open] #workbench-context-toggle").click()
      await el("#workbench-context-parts").waitFor()
      if (!linked && colorScheme === "light" && !phone) want(!await el("#workbench-compactions").count(), "there is a chip before the transcript was read")
      await context()
      await el(row(2)).waitFor()
      want((await el("#context-compactions-count").innerText()).trim() === "3", "the count is not 3")
      want(/After \/compact/.test(await el(row(0)).innerText()) && /178k → 34k/.test(await el(row(2)).innerText()), "a row does not say why or how much")

      await open(0, "?workbench=all")
      const pair = () => tab.evaluate(() => "pair" in document.documentElement.dataset)
      if (!phone && !await pair()) await el("#workbench-cards").click()
      await tab.waitForTimeout(600)
      if (await el("#workbench-context-toggle[aria-expanded=false]").count()) await el("#workbench-context-toggle").click()
      const chip = el("#workbench-compactions")
      await chip.waitFor()
      const line = (await chip.evaluate(el => el.parentElement.innerText)).replace(/\s+/g, " ")
      want(/^3 compactions .*11:36/.test(line), "the chip says " + line)
      await chip.evaluate(el => { el.parentElement.lastElementChild.textContent = "Yesterday 11:36\u00a0AM" })
      const left = await chip.evaluate(el => el.getBoundingClientRect().left - document.querySelector("#workbench-context-parts dt").getBoundingClientRect().left)
      want(Math.abs(left) < 1, "the chip stands " + left + " px from the rows over it")
      await fits("#workbench-context", "#thread-workbench")
      await taps("#workbench-compactions")
      await shot("chip")

      await chip.click()
      await el("#context-compactions").waitFor()
      await focused("#context-compactions-title", "the chip")
      const seen = await el("#context-compactions-title").evaluate(el => { const box = el.getBoundingClientRect(), card = el.closest("#inspector-context").getBoundingClientRect(); return box.top >= card.top - 1 && box.bottom <= card.bottom })
      want(seen, "the list is not in view")
      for (const time of await el("#context-compactions li .tabular-nums").all()) if (/11:36/.test(await time.innerText())) await time.evaluate(el => { if (!el.children.length && /11:36/.test(el.textContent)) el.textContent = "Yesterday 11:36\u00a0AM" })
      await fits("#context-compactions", "#thread-inspector")
      await taps("#context-compactions a")
      await shot("list")

      for (const way of ["Escape", "Back"]) {
        await el(row(1)).click()
        await el("#compact-summary").waitFor()
        want(!await el("#inspector-context").count(), "Context stands beside the summary")
        want(/compact=g-1/.test(tab.url()), "the address does not name it")
        await tab.waitForTimeout(300)
        await fits("#compact-view", "#thread-inspector")
        await taps("#compact-back")
        await taps("#compact-copy")
        await taps("#compact-summary summary")
        if (way === "Escape") await shot("summary")
        if (way === "Escape") await tab.keyboard.press("Escape")
        else await el("#compact-back").click()
        await el("#context-compactions").waitFor()
        await focused(row(1), way)
        want(!/compact=/.test(tab.url()), way + " keeps the address")
      }

      // From the divider in the thread, Escape goes back there and Back goes to the list.
      if (!linked) for (const way of ["Escape", "Back"]) {
        await open(0, "")
        const divider = '[id="compact-open-g-1:1"]'
        await el(divider).click()
        await el("#compact-summary").waitFor()
        await tab.waitForTimeout(400)
        if (way === "Escape") {
          await tab.keyboard.press("Escape")
          await el("#thread-inspector").waitFor({state: "detached"})
          await focused(divider, "Escape from the divider's summary")
        } else {
          await el("#compact-back").click()
          await el("#context-compactions").waitFor()
          await focused(row(1), "Back from the divider's summary")
        }
        want(!/compact=/.test(tab.url()), way + " from the divider keeps the address")
      }

      await open(0, "?compact=g-1:2")
      await el("#compact-summary").waitFor()
      await tab.waitForTimeout(400)
      await tab.keyboard.press("Escape")
      await el("#context-compactions").waitFor()
      await focused(row(2), "Escape after a reload")

      await open(1, "")
      await context()
      want(!await el("#context-compactions a, #context-compactions button").count(), "a row of Codex opens something")
      want(await el("#context-compactions-encrypted").count() === 1, "nothing says why a row of Codex opens nothing")
      await fits("#context-compactions", "#thread-inspector")
      await el("#context-compactions").scrollIntoViewIfNeeded()
      await shot("codex")

      await open(2, "")
      await context()
      await el("#context-compactions-failed").waitFor()
      await open(3, "")
      await context()
      await el("#context-compactions-none").waitFor()
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("\n"))
}
