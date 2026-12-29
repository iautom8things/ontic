// What stands in a finished answer takes its click: a link, a ticket, the evidence and Copy reply,
// in a thread here and in one of a linked machine.
async page => {
  const storageState = await page.context().storageState(), origin = new URL(page.url()).origin
  const proof = page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const width of [390, 1440]) for (const at of ["", "/instances/sparebox"]) {
    const phone = width === 390
    const context = await page.context().browser().newContext({storageState, isMobile: phone, hasTouch: phone,
      viewport: {width, height: 844}, reducedMotion: "reduce"})
    // No request leaves for the web.
    await context.route("https://example.com/**", route => route.fulfill({contentType: "text/html", body: "Guide"}))
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    // Headless Safari has no clipboard to write to, so what the page would copy is kept here.
    await tab.addInitScript(() => {
      window.copied = null
      const keep = async items => { window.copied = await (await items[0].getType("text/plain")).text() }
      Object.defineProperty(navigator, "clipboard", {value: {write: keep, writeText: async text => { window.copied = text }}})
    })
    const answer = tab.locator("#entries > [data-copy-row]").last()
    const open = async () => {
      await tab.goto(origin + at + "/chat/triage-pm")
      await tab.locator("[data-phx-main].phx-connected").waitFor()
      await answer.waitFor()
      await tab.waitForTimeout(500)
    }
    const press = locator => phone ? locator.tap() : locator.click()
    const step = async (name, run) => {
      try {
        await open()
        await run()
      } catch (error) { misses.push([width, at || "here", name].join(" ") + ": " + error.message.split("\n")[0]) }
    }
    await step("Copy reply", async () => {
      await press(answer.getByRole("button", {name: "Copy reply"}))
      await tab.waitForFunction(() => window.copied?.includes("follows the"))
    })
    await step("a web link", async () => {
      const opened = context.waitForEvent("page", {timeout: 10000})
      await press(answer.getByRole("link", {name: "guide"}))
      await (await opened).waitForURL("https://example.com/guide")
    })
    await step("a link to a page", async () => {
      await press(answer.getByRole("link", {name: "plan"}))
      await tab.waitForURL(origin + at + "/projects/triage")
    })
    await step("a ticket", async () => {
      await press(answer.locator("button[data-ticket]").first())
      await tab.locator("#ticket-drawer-description").waitFor()
      const title = await tab.locator("#ticket-drawer-title").innerText()
      if (title !== (at ? "Paint the pier" : "Check the import")) throw Error("The drawer says " + title)
      await tab.screenshot({path: await proof + "/answer-ticket-" + (at ? "linked" : "here") + "-" + width + ".png"})
    })
    if (!at) {
      await step("the evidence", async () => {
        await press(tab.locator("#entries a[id^=run-][id$=-evidence]").last())
        await tab.locator("#evidence-drawer").waitFor()
      })
    }
    await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
