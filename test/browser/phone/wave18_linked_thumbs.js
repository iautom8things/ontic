// A linked machine's tile gets a picture that is drawn late, with no new visit. It asks for it
// only while it is on screen, at a new address each time, and a page update changes neither.
async (page, {requests}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1440, 1000], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "light"
    })
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    // What reached the other machine, which draws the picture by the third time.
    const asks = () => requests().filter(r => r.startsWith("thumb " + width + " "))
    const same = (got, want, what) => { if (String(got) !== String(want)) misses.push(width + " " + what + ": " + got) }
    const until = async (n, ms) => {
      for (const end = Date.now() + ms; asks().length < n && Date.now() < end;) await tab.waitForTimeout(100)
    }
    const image = tab.locator("[id^=library-image-sparebox]")
    const tries = () => image.evaluate(i => new URL(i.src).searchParams.get("r"))
    // The page draws every tile again, as it does each minute.
    const update = async view => {
      await tab.evaluate(url => liveSocket.js().patch(url), address + "&view=" + view)
      await tab.waitForURL("**view=" + view)
      await tab.waitForTimeout(500)
    }
    const address = "/artifacts?machine=sparebox&q=harbor%20" + width
    try {
      await tab.goto(new URL(address, page.url()).href)
      await image.waitFor({state: "attached"})
      await until(1, 5000)
      await image.waitFor({state: "hidden"})
      await tab.screenshot({path: proof + "/wave18-words-" + width + ".png"})

      await tab.locator("[id^=library-row-]").last().scrollIntoViewIfNeeded()
      await tab.waitForTimeout(7000)
      same(asks().length, 1, "asks while off screen")

      await tab.locator("[id^=library-row-]").first().scrollIntoViewIfNeeded()
      await until(2, 2000)
      same(asks().length, 2, "asks once back on screen")
      await tab.waitForTimeout(500)
      same(await tries(), 1, "the first try")
      await update("list")
      same(await tries(), 1, "the first try after a page update")
      same(await image.isVisible(), false, "a picture that is still missing shows")

      await image.waitFor({state: "visible", timeout: 20000})
      same(await tries(), 2, "the second try")
      await update("grid")
      same(await tries(), 2, "the second try after a page update")
      same(await image.evaluate(i => !i.hidden && i.complete && i.naturalWidth > 0), true, "the picture is drawn")
      await tab.screenshot({path: proof + "/wave18-picture-" + width + ".png"})
      await tab.waitForTimeout(6000)
      same(asks(), Array(3).fill("thumb " + width + " theme=light"), "what the other machine was asked")

      // Another address from the server starts again, with no try on it.
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: "dark"}})))
      await until(4, 5000)
      same(asks()[3], "thumb " + width + " theme=dark", "the dark picture")
      same(await tries(), null, "a try on a new address")
      // Leaves the count where the next width starts.
      await until(6, 30000)
      await image.waitFor({state: "visible"})
      same(await tries(), 2, "the dark picture's second try")
    } catch (error) {
      misses.push(width + ": " + error.message.slice(0, 400))
      await tab.screenshot({path: proof + "/wave18-failed-" + width + ".png"})
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
