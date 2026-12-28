// Tiles on /artifacts turn into pictures of what they open, by day and by night.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1440, 1000], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "light"
    })
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    tab.on("response", r => { if (r.url().includes("/files/artifacts/") && !r.ok()) misses.push(width + " " + r.status() + " " + r.url()) })
    const tile = name => tab.locator("[id^=library-row-]", {hasText: name}).first()
    const shown = (name, part) => tab.waitForFunction(([name, part]) => {
      const row = [...document.querySelectorAll("[id^=library-row-]")].find(e => e.innerText.includes(name))
      const img = row?.querySelector("img")
      return img && !img.hidden && img.complete && img.naturalWidth > 0 && img.getAttribute("src").includes(part)
    }, [name, part], {timeout: 60000}).then(() => tile(name).locator("img").evaluate(i => [i.naturalWidth, i.naturalHeight]))
    const same = (got, want, what) => { if (String(got) !== String(want)) misses.push(width + " " + what + ": " + got) }
    try {
      await tab.goto(new URL("/artifacts", page.url()).href)
      await tab.waitForSelector(".phx-connected #library-tiles")
      await tab.screenshot({path: proof + "/wave17-words-" + width + ".png"})
      for (const theme of ["light", "dark"]) {
        // The page follows a theme picked while it is open.
        await tab.evaluate(choice => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice}})), theme)
        for (const name of ["retry-report.html", "latency.html", "Weekly review", "photo.png"]) {
          await tile(name).scrollIntoViewIfNeeded()
          same(await shown(name, "/thumb?theme=" + theme), "960,600", theme + " " + name)
        }
        await tile("small.png").scrollIntoViewIfNeeded()
        same(await shown("small.png", "?v="), "320,200", "small.png")
        // One that never settles and one with nothing to draw keep their words, with no spinner.
        for (const name of ["endless.html", "Team notes"]) same(await tile(name).locator("img, [role=status]").count(), 0, name)
        await tab.evaluate(() => document.querySelector("#main").scrollTo(0, 0))
        await tab.waitForTimeout(600)
        await tab.screenshot({path: proof + "/wave17-" + theme + "-" + width + ".png"})
      }
      if (await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)) misses.push(width + " scrolls sideways")
    } catch (error) {
      misses.push(width + ": " + error.message.slice(0, 400))
      await tab.screenshot({path: proof + "/wave17-failed-" + width + ".png"})
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
