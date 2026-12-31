// Holding Cmd numbers the rail's visible rows, and each digit opens the row that wears it,
// with every tree folded and with one unfolded. A chord works there too, beside the open workbench (ontic.web.shell.req.chords_and_shortcuts).
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  await page.setViewportSize({width: 1440, height: 900})
  const open = async path => {
    await page.goto(new URL(path, page.url()).href)
    await page.waitForSelector(".phx-connected #rail-trees", {state: "attached"})
    await page.evaluate(() => document.activeElement?.blur())
  }
  const hold = async () => {
    await page.keyboard.down("ControlOrMeta")
    const rows = await page.evaluate(() =>
      [...document.querySelectorAll("#rail-scroll a[data-thread-row]")].filter(row => row.offsetParent).slice(0, 9)
        .map(row => ({href: row.getAttribute("href"), hint: row.querySelector("[data-harness-slot]")?.dataset.cmdJump})))
    rows.forEach((row, i) => check(!row.hint || row.hint.endsWith(String(i + 1)), "Row " + (i + 1) + " reads " + row.hint))
    return rows
  }
  // Any thread among the nine numbered rows will do. The groups above decide which those are.
  await open("/chat/chief-of-staff")
  const start = (await hold())[1].href
  await page.keyboard.up("ControlOrMeta")
  for (const tree of ["folded", "unfolded"]) {
    await open(start)
    if (tree === "unfolded") {
      const fold = page.locator("[id^=tree-fold-][aria-expanded=false]").first()
      if (await fold.count()) await fold.click()
    }
    const rows = await hold()
    const current = rows.findIndex(row => row.href === start)
    check(current > 0 && rows[current].hint, "The open thread has no hint with its tree " + tree + ": " + JSON.stringify({start, rows}))
    const next = rows[current + 1]
    await page.keyboard.press(String(current + 2))
    await page.keyboard.up("ControlOrMeta")
    await page.waitForURL(url => url.pathname === next.href, {timeout: 9000})
  }
  await open(start)
  await page.waitForSelector("#thread-workbench[data-state=open]")
  await page.keyboard.press("g")
  await page.keyboard.press("h")
  await page.waitForURL(url => url.pathname === "/", {timeout: 9000})
}
