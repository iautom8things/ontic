// /artifacts shows an artifact once, says how many versions it has and opens the older ones.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1440, 1000], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "light"
    })
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    const tiles = name => tab.locator("[id^=library-row-]", {hasText: name})
    const same = (got, want, what) => { if (String(got) !== String(want)) misses.push(width + " " + what + ": " + got) }
    try {
      await tab.goto(new URL("/artifacts", page.url()).href)
      await tab.waitForSelector(".phx-connected #library-tiles")
      await tiles("speed.html").first().locator("img:not([hidden])").waitFor({timeout: 60000}).catch(() => {})
      await tab.waitForTimeout(4000)
      await tab.screenshot({path: proof + "/wave23-tiles-" + width + ".png"})
      same(await tiles("dark.html").count(), 0, "test copies")
      same(await tiles("speed.html").count(), 1, "reports")
      same(await tiles("Poller review").count(), 1, "tiles of one page")
      const tile = tiles("Poller review").first()
      same((await tile.locator("[data-versions]").innerText()).replace(/\s+/g, " ").trim(), "· 3 versions", "count")
      await tile.locator("a[data-row-link]").click()
      const versions = tab.locator("#artifact-versions button")
      await versions.nth(2).waitFor()
      same(await versions.count(), 3, "versions")
      await tab.waitForTimeout(1500)
      await tab.screenshot({path: proof + "/wave23-newest-" + width + ".png"})
      await versions.nth(2).click()
      await tab.waitForFunction(() => document.querySelector("#artifact-name")?.innerText.trim() === "Poller review")
      same(await versions.nth(2).getAttribute("aria-pressed"), "true", "older one picked")
      await tab.waitForTimeout(1500)
      await tab.screenshot({path: proof + "/wave23-older-" + width + ".png"})
      if (await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)) misses.push(width + " scrolls sideways")
    } catch (error) {
      misses.push(width + ": " + error.message.slice(0, 400))
      await tab.screenshot({path: proof + "/wave23-failed-" + width + ".png"})
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
