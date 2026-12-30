// A chart in a thread has its full height from the first frame it is drawn in, while the
// thread opens and while they scroll through it, so the text after it never moves
// (ontic.web.threads.req.shown_charts).
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const width of [1728, 1440, 1248, 390]) for (const colorScheme of ["dark", "light"]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height: 900}, storageState: await page.context().storageState(), colorScheme
    })
    // The heights each chart's row has had, frame by frame.
    await tab.addInitScript(() => {
      window.rows = {}
      const look = () => {
        for (const row of document.querySelectorAll("#entries > [id^=entry-part-]")) {
          const height = Math.round(row.getBoundingClientRect().height)
          const had = window.rows[row.id] ||= []
          if (had.at(-1) !== height) had.push(height)
        }
        requestAnimationFrame(look)
      }
      look()
    })
    await tab.goto(new URL("/chat/rain-gauge", page.url()).href)
    await tab.waitForSelector("#part-filed svg", {state: "attached"})
    await tab.evaluate(() => document.fonts.ready)
    for (const id of ["line", "many", "few", "filed"]) {
      await tab.locator("#part-" + id).scrollIntoViewIfNeeded()
      await tab.waitForTimeout(200)
    }
    const rows = await tab.evaluate(() => window.rows)
    console.log(width, colorScheme, JSON.stringify(rows))
    if (Object.keys(rows).length !== 4) misses.push(width + " shows " + Object.keys(rows))
    for (const [id, had] of Object.entries(rows)) if (had.length > 1) misses.push(width + " " + colorScheme + " " + id + " " + had.join(" then "))
    await tab.locator("#part-many").scrollIntoViewIfNeeded()
    await tab.screenshot({path: proof + "/charts-" + colorScheme + "-" + width + ".png"})
    await tab.close()
  }
  if (misses.length) throw Error(misses.join("; "))
}
