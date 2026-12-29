// What stands in a finished answer takes its click: a link, a ticket, the evidence and Copy reply,
// in a thread here and in one of a linked machine. The newest Copy reply shows.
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
    // A thread opens at what waits in it, which can leave the answer half under the header.
    const show = locator => locator.evaluate(node => node.scrollIntoView({block: "center"}))
    const press = async locator => {
      await show(locator)
      await (phone ? locator.tap() : locator.click())
    }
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
    // The newest reply's Copy always shows, also with a tool's row below it. On a desk that hovers
    // the older ones wait for the pointer. The marks are back after a patch that drops them.
    await step("Copy reply stays under the newest reply", async () => {
      const seen = () => tab.evaluate(() => {
        const rows = [...document.querySelectorAll("#entries > [data-copy-row]")]
        const shows = row => getComputedStyle(row.querySelector(".o-copy-row")).opacity === "1"
        return {newest: shows(rows.at(-1)), older: rows.slice(0, -1).some(shows),
          last: document.getElementById("entries").dataset.lastRow}
      })
      const must = async (when, last) => {
        await tab.mouse.move(1, 1)
        await tab.waitForTimeout(400)
        const now = await seen()
        if (!now.newest || (!phone && now.older) || now.last !== last) throw Error(when + " " + JSON.stringify(now))
      }
      const last = await tab.evaluate(() => document.getElementById("entries").lastElementChild.dataset.row)
      await must("as it opens", last)
      await tab.evaluate(() => {
        const row = document.createElement("div")
        row.dataset.row = "other"
        row.textContent = "A tool ran"
        document.getElementById("entries").append(row)
      })
      await must("with a row below", "other")
      await tab.evaluate(() => {
        delete document.getElementById("entries").dataset.lastRow
        document.querySelector("[data-newest-copy]").removeAttribute("data-newest-copy")
      })
      await must("after a patch", "other")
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
    if (phone) {
      // A ticket, a file and an id each stand right under a link. Each tap lands on the edge that faces the other.
      const ticket = () => tab.locator("#ticket-drawer-description").waitFor()
      // A file opens its full path. So does an id here, and in a linked thread it is copied.
      const sheet = under => under.and(tab.locator("[aria-expanded=true]")).waitFor()
      const copied = () => tab.waitForFunction(() => window.copied?.startsWith("5b0f3a1c-7d42"))
      for (const [what, words, name, mark, opens, url] of [
        ["a ticket", "follows the", "plan", "button[data-ticket]", ticket, origin + at + "/projects/triage"],
        ["a file", "steps.ex", "notes", ".md-ref", sheet],
        ["an id", "is its record", "entry", ".md-ref", at ? copied : sheet]
      ]) {
        const line = answer.locator("p", {hasText: words})
        const link = line.getByRole("link", {name}), under = line.locator(mark)
        const boxes = async () => {
          await show(under)
          const [a, b] = [await link.boundingBox(), await under.boundingBox()]
          const x = (Math.max(a.x, b.x) + Math.min(a.x + a.width, b.x + b.width)) / 2
          if (x < b.x || x > b.x + b.width || b.y < a.y + a.height / 2 || b.y > a.y + a.height + 12)
            throw Error("It does not stand under the link")
          return {a, b, x}
        }
        await step("a link right over " + what, async () => {
          const {a, x} = await boxes()
          const opened = url ? null : context.waitForEvent("page", {timeout: 10000})
          await tab.touchscreen.tap(x, a.y + a.height - 3)
          await (url ? tab.waitForURL(url) : (await opened).waitForURL("https://example.com/guide"))
        })
        await step(what + " right under a link", async () => {
          const {b, x} = await boxes()
          await tab.touchscreen.tap(x, b.y + 5)
          await opens(under)
        })
      }
      for (const [what, mark, opens] of [["ticket", "button[data-ticket]", ticket], ["file", ".md-ref", sheet]]) {
        await step("the 44 px of a " + what + " alone in its line", async () => {
          const alone = answer.locator("li > " + mark)
          await show(alone)
          const box = await alone.boundingBox()
          await tab.touchscreen.tap(box.x + box.width / 2, box.y + box.height / 2 + 20)
          await opens(alone)
        })
      }
    }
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
