// The Sentry tab: who has each error, the one that needs the owner first and on screen, and its
// details in one tap (ontic.web.project.req.sentry_tab).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-sentry")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/sentry-" + name + "-" + at + ".png"})
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), name + " scrolls sideways")
    }
    const open = async slug => {
      await tab.goto(new URL("/projects/" + slug + "?tab=sentry", page.url()).href)
      await tab.locator(".phx-connected #sentry-tab").waitFor()
    }
    try {
      await open("checkout")
      const first = tab.locator("#sentry-lanes li").first()
      await first.getByText("Tax rates did not come in time").waitFor()
      const box = await first.boundingBox()
      want(box.y >= 0 && box.y + box.height <= height, "the error that needs the owner is off screen: " + Math.round(box.y))
      want(await first.getByText("Nobody is on it").isVisible(), "it does not say what it needs")
      const low = await tab.locator("#sentry-lanes [phx-click=sentry-open]").evaluateAll(all => Math.min(...all.map(el => el.getBoundingClientRect().height)))
      want(low >= 40, "a row is " + Math.round(low) + " px high")
      await shot("1-busy")
      await tab.locator("#sentry-days-7").click()
      await tab.locator("#sentry-days-7[aria-pressed=true], #sentry-days-7[aria-checked=true]").waitFor()
      await shot("1-week")
      await tab.locator("#sentry-days-2").click()
      await tab.locator("#sentry-lanes [phx-click=sentry-open]").first().click()
      await tab.locator("#sentry-details-title").waitFor()
      await shot("2-details")
      want(await tab.locator("#sentry-answers button").count() === 3, "it takes no answer")
      // On the phone a closing sheet goes one step back in the history.
      await tab.keyboard.press("Escape")
      await tab.locator("#sentry-details").waitFor({state: "detached"})
      await tab.waitForTimeout(500)
      await open("ledger")
      await tab.locator("#sentry-needs[data-needs='0']").waitFor()
      await shot("3-quiet")
      await open("catalog")
      await tab.getByText("Tax rates did not come in time").first().waitFor()
      await shot("4-first-days")
      await open("shipping")
      await shot("5-no-watch")
      await tab.locator("#sentry-begin").click()
      await tab.locator("#sentry-watch-form").waitFor()
      await shot("6-setup")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
