// The page goes along when its thread goes on on another machine, with what was sent on the way
// and what stands in the field. The old thread says where it went on (ontic.web.threads.req.went_on).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-move-follows")
  const old = "/chat/01a2cd00-0000-7000-8000-000000000059"
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/move-follows-" + name + "-" + at + ".png"})
    }
    const went = tab.locator("#went-on"), field = tab.locator("#composer-input")
    try {
      await tab.goto(new URL(old, page.url()).href)
      await tab.locator(".phx-connected").first().waitFor()
      // From the second round on the thread is gone already.
      if (await went.count()) await tab.locator("#went-on-here").click()
      await field.waitFor()
      await tab.waitForTimeout(500)
      await act("crane-leaves")
      await tab.locator("#composer-place-line", {hasText: "Moving to Cedar on sparebox."}).waitFor()
      await field.fill("Where do you run now?")
      await tab.locator("#composer-send").click()
      await field.fill("And is the crane fixed?")
      await act("crane-arrives")
      await tab.waitForURL("**/instances/sparebox/chat/crane-moved")
      await tab.locator("#entries, #thread-pending").getByText("Where do you run now?").first().waitFor()
      await tab.waitForFunction(() => document.getElementById("composer-input")?.value === "And is the crane fixed?")
      want(!await went.count(), "the new thread says that it went on")
      await shot("1-there")
      await field.fill("")
      await tab.goto(new URL(old, page.url()).href)
      await went.waitFor()
      want((await went.innerText()).includes("This thread went on in Cedar on sparebox."), "the old thread does not say where it went on")
      want(!await field.count(), "the old thread has a message field")
      want(!await tab.locator("#entries").getByText("Where do you run now?").count(), "the message landed in the old thread")
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")
      await shot("2-old")
      await tab.locator("#went-on-here").click()
      await field.waitFor()
      want(await field.inputValue() === "", "the old field kept the words")
      await tab.locator("#composer-place-button").click()
      const why = tab.locator("#place-machine-sparebox:disabled + p", {hasText: "It runs on sparebox now."})
      await why.scrollIntoViewIfNeeded()
      want(await why.locator("a[href='/instances/sparebox/chat/crane-moved']").count() === 1, "the menu has no Open")
      await shot("3-menu")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
