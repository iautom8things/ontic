// What a linked thread asked stands where it was asked, waiting or answered, after a reload, by its
// link and in the evidence (ontic.web.threads.req.linked_answered).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-answered-there")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/answered-there-" + name + "-" + at + ".png"})
    }
    const open = async query => {
      await tab.goto(new URL("/instances/sparebox/chat/invoice-far" + query, page.url()).href)
      await tab.locator(".phx-connected #entry-msg-a-6").waitFor()
    }
    const order = () => tab.evaluate(() => [...document.querySelectorAll("#thread-body section[data-marker], #entries [id^=entry-msg-]")]
      .map(e => e.dataset.marker ? e.innerText.split("\n")[0] + (e.dataset.status === "pending" ? "?" : "!") : e.id.slice(10)).join(" "))
    try {
      for (const time of ["opened", "reloaded"]) {
        await open("")
        await shot("1-" + time)
        const seen = await order()
        want(/a-1 .*Rounding! .*a-4 .*Send date\? .*a-6/.test(seen), time + " reads: " + seen)
      }
      const marker = await tab.locator("#entries section[data-marker]").first().getAttribute("data-marker")
      const card = tab.locator("#entries section[data-marker]", {hasText: "Rounding"})
      want(await card.count() === 1 && (await card.innerText()).includes("Only the total"), "the answer is gone")
      const wide = await tab.evaluate(() => document.documentElement.scrollWidth - innerWidth)
      want(wide <= 0, "the page scrolls sideways")
      await card.locator("button").click()
      await tab.locator("#workbench-linked").getByText("Only the total").first().waitFor()
      await shot("2-workbench")
      await open("?item=h-" + (Number(marker.split("-h-")[1]) - 1))
      await tab.locator("#remote-holds, #remote-item").first().waitFor()
      await shot("3-link")
      const found = tab.locator("#remote-holds")
      want(await found.count() === 1 && (await found.innerText()).includes("A4"), "the link finds no answer")
      await open("?evidence=run-toolu_round")
      const line = tab.locator("#evidence-drawer #call-toolu_round")
      await line.waitFor()
      await shot("4-evidence")
      want((await line.innerText()).includes("Answered"), "the evidence says no outcome: " + await line.innerText())
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
