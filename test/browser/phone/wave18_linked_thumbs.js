// A linked machine's tile gets a picture that is drawn late, with no new visit, and asks for
// it only while it is on screen.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1440, 1000], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "light"
    })
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    const picture = await page.screenshot()
    let asks = 0
    // Drawn by the third time it is asked for.
    await tab.route("**/instances/sparebox/files/artifacts/*/thumb?*", route => {
      asks += 1
      return asks < 3
        ? route.fulfill({status: 404, body: "Not found", headers: {"cache-control": "private, no-cache"}})
        : route.fulfill({status: 200, contentType: "image/png", body: picture, headers: {"cache-control": "private, no-cache"}})
    })
    const same = (got, want, what) => { if (got !== want) misses.push(width + " " + what + ": " + got) }
    const until = async (n, ms) => {
      for (const end = Date.now() + ms; asks < n && Date.now() < end;) await tab.waitForTimeout(100)
    }
    const image = tab.locator("[id^=library-image-sparebox]")
    try {
      await tab.goto(new URL("/artifacts?machine=sparebox&q=harbor", page.url()).href)
      await image.waitFor({state: "attached"})
      await until(1, 5000)
      await image.waitFor({state: "hidden"})
      await tab.screenshot({path: proof + "/wave18-words-" + width + ".png"})

      await tab.locator("[id^=library-row-]").last().scrollIntoViewIfNeeded()
      await tab.waitForTimeout(7000)
      same(asks, 1, "asks while off screen")

      await tab.locator("[id^=library-row-]").first().scrollIntoViewIfNeeded()
      await until(2, 2000)
      same(asks, 2, "asks once back on screen")
      same(await image.isVisible(), false, "a picture that is still missing shows")

      await image.waitFor({state: "visible", timeout: 20000})
      same(await image.evaluate(i => i.complete && i.naturalWidth > 0), true, "the picture is drawn")
      await tab.screenshot({path: proof + "/wave18-picture-" + width + ".png"})
      await tab.waitForTimeout(6000)
      same(asks, 3, "asks once it has the picture")
    } catch (error) {
      misses.push(width + ": " + error.message.slice(0, 400))
      await tab.screenshot({path: proof + "/wave18-failed-" + width + ".png"})
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
