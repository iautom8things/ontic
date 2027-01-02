// Logs beside the workbench with long data (ontic.web.threads.req.thread_usage): a card clips what is
// wider than it, so the page never scrolls sideways and only the boxes inside tell.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-long-usage")
  await act("seed-tide-desk")

  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1966, 1110], [1440, 900], [390, 844]]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, isMobile: phone})
    tab.setDefaultTimeout(10000)
    const el = selector => tab.locator(selector)
    for (const slug of ["grain-store", "tide-desk"]) {
      const at = [slug, width, colorScheme].join("-")
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      const shot = name => tab.screenshot({path: proof + "/paired-" + name + "-" + at + ".png"})
      // What stands past the card's edge, but for text that ends in an ellipsis.
      const fits = async (card, what) => {
        const wide = await el(card).evaluate(card => {
          const edge = card.getBoundingClientRect().right
          return [...card.querySelectorAll("*")].filter(el => {
            const box = el.getBoundingClientRect()
            if (box.width <= 1 || box.right <= edge + 1 || !el.checkVisibility({visibilityProperty: true})) return false
            for (let up = el.parentElement; up !== card; up = up.parentElement) if (getComputedStyle(up).textOverflow === "ellipsis") return false
            return true
          }).map(el => (el.id || el.tagName + "." + el.className).toString().slice(0, 70) + " by " + Math.round(el.getBoundingClientRect().right - edge))
        })
        want(!wide.length, what + " passes the card's edge: " + wide.slice(0, 6).join(", "))
        const moves = await el(card).evaluate(card => [...card.querySelectorAll("*")].filter(el => el.clientWidth > card.clientWidth - 40 && el.scrollWidth > el.clientWidth + 1 && /auto|scroll/.test(getComputedStyle(el).overflowX)).map(el => (el.id || el.className) + " by " + (el.scrollWidth - el.clientWidth)))
        want(!moves.length, what + " scrolls sideways: " + moves)
      }
      const logs = value => tab.evaluate(value => liveSocket.execJS(document.getElementById("thread"), JSON.stringify([["push", {event: "inspect_tab", value: {tab: value}}]])), value)
      try {
        await tab.goto(new URL("/chat/" + slug, page.url()).href)
        await el(".phx-connected #thread-top").waitFor()
        await tab.waitForTimeout(900)
        if (!await el("#thread-workbench[data-state=open]").count()) await el("#workbench-toggle").click()
        await el("#thread-workbench[data-state=open]").waitFor()
        if (slug === "grain-store") await el("#workbench-terminal-list [data-item]").waitFor()
        await tab.waitForTimeout(900)
        await shot("workbench")
        await fits("#thread-workbench", "the workbench alone")
        if (!phone) {
          await el("#workbench-cards").click()
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
        }
        for (const name of ["usage", "evidence", "ledger", "context"]) {
          await logs(name)
          await el("#inspector-tabs [data-value=" + name + "][aria-selected=true], #inspector-tabs [data-value=" + name + "][aria-checked=true], #inspector-tabs [data-value=" + name + "][aria-pressed=true]").first().waitFor()
          if (name === "usage") await el("#thread-usage-tokens").waitFor()
          await tab.waitForTimeout(700)
          if (!phone) {
            want(await tab.evaluate(() => "pair" in document.documentElement.dataset), "there are not two cards")
            await fits("#thread-workbench", "the workbench beside " + name)
          }
          await shot(name)
          await fits("#thread-inspector, #evidence-drawer", name)
          if (name !== "usage") continue
          const top = await el("#thread-usage").evaluate(el => {
            const scroller = el.closest("[data-reveal-scope]"), box = scroller.getBoundingClientRect()
            return {title: el.querySelector("h3").getBoundingClientRect().top - box.top, period: el.querySelector("#thread-usage-period-button").getBoundingClientRect().top - box.top, scrolled: scroller.scrollTop, height: box.height, wide: scroller.scrollWidth - scroller.clientWidth, left: scroller.scrollLeft}
          })
          want(top.title >= 0 && top.period >= 0, "the tabs cut the heading: " + JSON.stringify(top))
          want(top.wide <= 1, "Usage scrolls sideways by " + top.wide)
          for (const row of ["models", "started", "sessions", "tokens"]) await el("#thread-usage-" + row + " > summary").click()
          await tab.waitForTimeout(300)
          await fits("#thread-inspector", "usage with its rows open")
          await shot("usage-open")
        }
      } catch (error) {
        misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
        await shot("miss").catch(() => {})
      }
    }
    await tab.close()
  }
  await act("terminals-off")
  if (misses.length) throw new Error(misses.join("\n"))
}
