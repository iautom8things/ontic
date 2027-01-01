// The header of a thread on the desk has Run free, Session info and More, here and on a linked thread
// (ontic.web.threads.req.panel_tabs). Where the panel floats over the thread the header has the
// way in too. What left the header is in More, its key still works, and what waits or failed in the
// Ledger shows on Logs, which leads there.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-lineage")
  await act("seed-thread-info")
  await act("seed-answered-there")
  await act("watch-fails")
  const finder = await page.context().browser().newPage({storageState, viewport: {width: 1440, height: 900}})
  await finder.goto(new URL("/chat/harbor-crew?workbench=all", page.url()).href)
  const here = new URL(await finder.locator("#workbench-lineage a[data-lineage]", {hasText: "Rebuild the quay scheduler"}).getAttribute("data-phone-href"), page.url()).pathname
  await finder.close()

  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1440, 900], [1180, 800], [780, 900], [390, 844]]) {
    for (const [where, path] of [["here", here], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
      const phone = width === 390, at = [where, width, colorScheme].join("-")
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, reducedMotion: "reduce"})
      tab.setDefaultTimeout(10000)
      tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
      const el = (selector, opts) => tab.locator(selector, opts)
      const shot = async name => {
        await tab.waitForTimeout(400)
        await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
        await tab.screenshot({path: proof + "/header-" + name + "-" + at + ".png"})
      }
      const key = id => tab.evaluate(id => window.dispatchEvent(new Event(id)), id)
      try {
        await tab.goto(new URL(path, page.url()).href)
        await el(".phx-connected #thread-top").waitFor()
        await tab.waitForTimeout(1200)
        await shot("1-thread")
        const room = await tab.evaluate(() => document.documentElement.dataset.room)
        const stands = room === "one" || room === "both"
        const head = await el("#thread-header").evaluate(head => {
          const shown = [...head.querySelectorAll("button, a")].filter(el => el.checkVisibility() && el.getBoundingClientRect().width)
          const box = el => el.getBoundingClientRect()
          const acts = shown.filter(el => /switch|toggle|info$|attention/.test(el.id))
          return {
            acts: acts.map(el => el.id),
            covered: acts.filter(el => { const b = box(el); return !el.contains(document.elementFromPoint(b.x + b.width / 2, b.y + b.height / 2)) }).map(el => el.id),
            over: acts.some((el, n) => n && box(el).left < box(acts[n - 1]).right - 1),
            title: box(head.querySelector("#thread-title")).width,
            height: box(head).height,
            words: (head.querySelector("label[for=permission-switch]")?.getBoundingClientRect().width || 0) > 20,
            wide: document.documentElement.scrollWidth > innerWidth || head.scrollWidth > head.clientWidth
          }
        })
        const may = phone ? [] : ["permission-switch", "thread-info"]
        const way = stands ? [] : ["workbench-toggle", "ledger-attention"]
        const allowed = [...may, ...way, "thread-more-toggle"]
        want(head.acts.every(id => allowed.includes(id)), "the header has " + head.acts)
        want(head.acts.includes("thread-more-toggle") && (stands || head.acts.includes("workbench-toggle")), "the header lacks a way: " + head.acts)
        if (stands) want(may.every(id => head.acts.includes(id)), "the header lacks one of " + may + ": " + head.acts)
        want(!head.covered.length && !head.over, "buttons lie over each other: " + head.covered)
        want(head.title >= 80 && !head.wide, "the title has " + head.title + " px")
        want(head.height <= 73, "the header is " + head.height + " px high")
        if (stands) want(head.words, "the switch has no words")

        // Beside the text what failed stands on Logs, and a tap leads to it.
        if (stands) {
          const logs = el("#panel-tabs-logs")
          want(await logs.locator("[data-failed]").isVisible(), "Logs does not say what failed")
          const cut = await el("#panel-tabs button").evaluateAll(all => all.filter(b => { const r = b.getBoundingClientRect(); return [r.left + 3, r.right - 3].some(x => !b.contains(document.elementFromPoint(x, r.y + r.height / 2))) }).map(b => b.id))
          want(!cut.length, "the tabs are covered: " + cut)
          await logs.click()
          await el("#inspector-tabs-ledger[aria-checked=true]").waitFor()
          await shot("2-ledger")
          await el("#inspector-close").click()
          await el("#thread-inspector").waitFor({state: "detached"})
        } else want(await el("#ledger-attention").isVisible() || (phone && head.acts.includes("workbench-toggle")), "the Ledger's count is gone")

        // Nobody loses a way: More has each, and the keys need no button.
        await el("#thread-more-toggle").click()
        await el("#thread-more[data-state=open]").waitFor()
        for (const name of ["Activity", "Session info", ...(where === "here" ? ["Diff"] : []), ...(phone ? [] : ["Workbench"])])
          want(await el("#thread-more").getByText(name, {exact: true}).first().isVisible(), "More has no " + name)
        await shot("3-more")
        await tab.keyboard.press("Escape")
        await el("#thread-more[data-state=open]").waitFor({state: "detached"})
        if (phone) continue
        await key("ontic:toggle-inspector")
        await el("#thread-inspector, #evidence-drawer").first().waitFor()
        await key("ontic:toggle-inspector")
        await el("#thread-inspector, #evidence-drawer").first().waitFor({state: "detached"})
        if (where === "here") {
          await key("ontic:toggle-diff")
          await el("#diff-sheet").waitFor()
          await key("ontic:toggle-diff")
          await el("#diff-sheet").waitFor({state: "detached"})
        }
        if (stands) {
          await el("#thread-info").click()
          await el("#session-info").waitFor()
          await shot("4-info")
          await el("#thread-info").click()
          await el("#session-info").waitFor({state: "detached"})
        }
      } catch (error) {
        misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
        await shot("miss").catch(() => {})
      } finally {
        await tab.close()
      }
    }
  }
  if (misses.length) throw new Error(misses.join("; "))
}
