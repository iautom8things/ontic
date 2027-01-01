// Two cards beside a thread (ontic.web.threads.req.two_cards): one button makes the room, the sidebar
// folds for as long as they stand, and a choice of one card in a wide window holds.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-answered-there")
  await act("seed-artifacts-beside")

  for (const colorScheme of ["dark", "light"]) for (const width of [1324, 1366, 1440, 1728]) {
    const wide = width === 1728
    const context = await page.context().browser().newContext({storageState, viewport: {width, height: 860}, colorScheme})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    let at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const el = (selector, opts) => tab.locator(selector, opts)
    const shot = async name => { await tab.waitForTimeout(300); await tab.screenshot({path: proof + "/two-cards-" + name + "-" + at + ".png"}) }
    const settle = async () => {
      await tab.waitForTimeout(450)
      await tab.waitForFunction(() => !document.getAnimations().some(a => a.playState === "running" && a.effect?.target?.closest?.("#rail-frame, .o-sheet")))
      await tab.waitForTimeout(150)
    }
    const now = () => tab.evaluate(() => {
      const root = document.documentElement, seen = el => el && el.checkVisibility({visibilityProperty: true})
      const box = el => { const {x, y, width, height} = el.getBoundingClientRect(); return [x, y, width, height].map(Math.round) }
      const first = document.querySelector("#thread-workbench:not([data-under])[data-state=open]")
      const second = [...document.querySelectorAll(".o-inspector:not([data-under])")].find(seen)
      const buttons = [...document.querySelectorAll("#panel-tabs button, .o-panel-acts button, .o-inspector [data-panel-head] button")].filter(seen)
      return {
        first: seen(first) ? box(first) : null, second: second ? box(second) : null, text: box(document.querySelector("#thread-col")),
        line: box(document.querySelector("#entries article"))[2], side: root.dataset.sidebar !== "hidden", kept: localStorage.getItem("ontic:sidebar"),
        covered: buttons.filter(el => { const b = el.getBoundingClientRect(); return [b.left + 3, b.right - 3].some(x => !el.contains(document.elementFromPoint(x, b.y + b.height / 2))) }).map(el => el.id).join(),
        flat: document.documentElement.scrollWidth <= innerWidth
      }
    })
    const place = s => JSON.stringify([s.first, s.second, s.text, s.side])
    const pair = async what => {
      const s = await now()
      if (!s.first || !s.second) return want(false, what + ": there are not two cards " + JSON.stringify(s)) || s
      const [x1, y1, w1, h1] = s.first, [x2, y2, w2, h2] = s.second
      want(x2 - x1 - w1 >= 8 && x2 + w2 <= width - 8, what + ": the cards stand at " + s.first + " and " + s.second)
      want(y1 === y2 && h1 === h2, what + ": one card is higher " + s.first + " and " + s.second)
      want(w1 >= 320 && w2 >= 320, what + ": a card is too narrow " + w1 + " and " + w2)
      want(s.text[0] + s.text[2] <= x1, what + ": the first card lies on the text, which ends at " + (s.text[0] + s.text[2]))
      want(s.line >= 538, what + ": the text has " + s.line + " px")
      const cut = await el("#inspector-tabs button span.truncate, #diff-tabs button span.truncate").evaluateAll(all => all.filter(el => el.scrollWidth > el.clientWidth).map(el => el.innerText))
      want(!cut.length, what + " cuts these tabs: " + cut)
      want(!s.covered, what + " covers these buttons: " + s.covered)
      want(s.flat, what + ": the page scrolls sideways")
      return s
    }
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      await tab.waitForTimeout(900)
      if (!await el("#thread-workbench[data-state=open]").count()) await el("#workbench-toggle").click()
      await el("#thread-workbench[data-state=open]").waitFor()
      await settle()
    }
    try {
      for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
        at = where + "-" + width + "-" + colorScheme
        await open(path)
        const before = await now()
        want(before.side && !before.second && !before.covered, "it starts with " + JSON.stringify(before))
        await shot("0-one")
        for (const way of ["button", "close"]) {
          await el("#workbench-cards").click()
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
          await settle()
          const two = await pair("Logs by the " + way)
          want(two.side === wide, "the sidebar is " + (two.side ? "there" : "folded"))
          want(two.kept === null, "the fold is kept as their choice")
          want(await el("#workbench-cards").getAttribute("aria-pressed") === "true", "the button is not pressed")
          if (way === "button") {
            await shot("1-logs")
            await el("#panel-tabs-artifacts").click()
            await el("#artifacts-rows > li").first().waitFor()
            await settle()
            const art = await pair("Artifacts")
            want(place(art) === place(two), "Artifacts moves the cards from " + place(two) + " to " + place(art))
            await shot("2-artifacts")
            if (wide) break
            await el("#workbench-cards").click()
          } else await el("#inspector-close, #evidence-close").filter({visible: true}).first().click()
          await el(".o-inspector:visible").first().waitFor({state: "detached"}).catch(() => {})
          await settle()
          const after = await now()
          want(place(after) === place(before), "the " + way + " leads from " + place(before) + " to " + place(after))
        }
        if (wide) {
          // One card is their choice here: it holds over a reload, and Logs is a tab of it.
          await el("#workbench-cards").click()
          await settle()
          want(place(await now()) === place(before), "one card stands at " + place(await now()))
          await open(path)
          await el("#panel-tabs-logs").click()
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
          await settle()
          const one = await now()
          want(!one.first && one.second && one.second.join() === before.first.join(), "Logs is no tab of the one card: " + place(one))
          want(!one.covered, "Logs covers these buttons: " + one.covered)
          await shot("3-one-logs")
          await el("#logs-cards").click()
          await settle()
          await pair("from Logs")
          await open(path)
          await tab.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
          await settle()
          await pair("by itself")
        } else {
          // A sidebar that they folded stays folded.
          await el("#sidebar-toggle").click()
          await settle()
          await el("#workbench-cards").click()
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
          await settle()
          await pair("with their fold")
          await el("#workbench-cards").click()
          await settle()
          const own = await now()
          want(!own.side && own.kept === "hidden", "their own fold is gone")
          await el("#sidebar-toggle").click()
          await settle()
          // The sidebar they bring back under two cards ends them.
          await el("#workbench-cards").click()
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
          await settle()
          await el("#sidebar-toggle").click()
          await settle()
          const back = await now()
          want(back.side && !(back.first && back.second), "with the sidebar back stands " + place(back))
          // Another page has the sidebar again.
          await open(path)
          await el("#workbench-cards").click()
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
          await settle()
          await tab.evaluate(() => window.liveSocket.js().navigate("/"))
          await tab.waitForURL(url => url.pathname === "/")
          await settle()
          want(await tab.evaluate(() => document.documentElement.dataset.sidebar !== "hidden" && !("pair" in document.documentElement.dataset)), "the sidebar stays away on Home")
        }
        await tab.evaluate(() => localStorage.removeItem("ontic:panel-cards"))
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    } finally {
      await context.close()
    }
  }
  if (misses.length) throw new Error(misses.join("; "))
}
