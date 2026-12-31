// A thread goes to another machine with one pick, the machine, and a machine that cannot take it
// says why at its row (ontic.web.threads.req.place_button).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-move-there")
  const id = "01a2cd00-0000-7000-8000-000000000059"
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/move-there-" + name + "-" + at + ".png"})
    }
    for (const [from, path] of [["here", "/chat/" + id], ["linked", "/instances/sparebox/chat/crane-far"]]) {
      try {
        await tab.goto(new URL(path, page.url()).href)
        await tab.locator(".phx-connected #composer-place-button").waitFor()
        await tab.waitForTimeout(500)
        await tab.locator("#composer-place-button").click()
        const machines = tab.locator("[id^=place-machine-]")
        await machines.first().waitFor()
        await machines.last().scrollIntoViewIfNeeded()
        const adds = tab.locator("#place-machine-boathouse:enabled + p", {hasText: /One tap clones the repo there \(42 MB\), adds Cedar and moves the thread/})
        await adds.waitFor()
        await machines.last().scrollIntoViewIfNeeded()
        await shot(from + "-1-menu")
        const row = tab.locator("[id^=place-machine-]:not([aria-current=true])").and(tab.locator(":enabled"))
        want(await row.count() === 2, from + ": not two machines can take it: " + await row.count())
        want(await tab.locator("#place-machine-lighthouse:disabled + p", {hasText: "Takes no work threads"}).count() === 1, from + ": lighthouse says no reason")
        want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
        await row.and(tab.locator("#place-machine-" + (from === "here" ? "boathouse" : "homebox"))).click()
        await tab.locator("#composer-place-line, #place-back, #place-confirm").or(tab.locator("body:not(:has(#place-sheet))")).first().waitFor()
        // The row that clones said before what stays behind. A plain move asks first.
        if (from === "linked") await tab.locator("#place-confirm", {hasText: "1 file stays behind"}).waitFor().then(() => tab.locator("#place-move").click())
        await tab.locator("#place-sheet").waitFor({state: "detached", timeout: 3000}).catch(() => want(false, from + ": the pick asks for more"))
        // sparebox pushes nothing here, so its page is read again.
        if (from === "linked" && !await tab.locator("#place-sheet").count()) await tab.reload()
        await tab.waitForTimeout(500)
        await shot(from + "-2-picked")
        want((await tab.locator("#composer-place-line").innerText({timeout: 2000})).startsWith(from === "here" ? "Copies the repo to boathouse, then adds Cedar and moves there." : "Moves to Cedar on "), from + ": it does not say where the thread goes")
        await tab.locator("#place-stay").click()
        await tab.waitForTimeout(500)
      } catch (error) {
        misses.push(at + " " + from + " " + error.message.split("\n").slice(0, 3).join(" "))
        await shot(from + "-miss").catch(() => {})
      }
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
