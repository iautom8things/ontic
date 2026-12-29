// Pin, Snooze and Archive lie on the end of a sidebar row under the pointer or the keyboard.
// Nothing in the row moves for them, and they leave its counts and its harness mark clear.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  const looks = [["light", null], ["dark", null], ["light", "220"], ["dark", "420"]]
  for (const [scheme, kept] of looks) {
    const name = scheme + (kept ? "-" + kept : "")
    const context = await page.context().browser().newContext({
      viewport: {width: 1512, height: 945}, storageState: await page.context().storageState(), colorScheme: scheme
    })
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => misses.push(name + " page error: " + error.message.slice(0, 200)))
    // A widget's sandboxed frame has no storage.
    if (kept) await tab.addInitScript(width => { if (window === top) localStorage.setItem("ontic:rail-width", width) }, kept)
    const shot = what => tab.screenshot({path: proof + "/wave26-" + what + "-" + name + ".png", clip: {x: 0, y: 0, width: 620, height: 945}})
    try {
      await tab.goto(new URL("/projects", page.url()).href)
      await tab.waitForSelector(".phx-connected #rail-scroll .o-row-quick", {state: "attached"})
      await tab.waitForTimeout(700)
      const ids = await tab.evaluate(() => [...document.querySelectorAll("#rail-scroll .o-row-quick")].map(q => q.parentElement.querySelector(":scope > a").id))
      const read = id => tab.evaluate(id => {
        const row = document.getElementById(id).parentElement
        const box = e => { const r = e.getBoundingClientRect(); return [r.left, r.top, r.right, r.bottom].map(n => Math.round(n * 2) / 2) }
        const link = row.querySelector(":scope > a")
        const quick = row.querySelector(":scope > .o-row-quick")
        const q = quick.getBoundingClientRect()
        const clear = [...row.querySelectorAll(":scope > .o-row-count > *, :scope > .o-row-active > *, :scope > a > [data-harness-slot] > *")]
        return {
          places: JSON.stringify([link, ...link.querySelectorAll("*"), ...clear].map(box)),
          shows: getComputedStyle(quick).opacity === "1",
          on: clear.filter(e => { const r = e.getBoundingClientRect(); return r.width && r.left < q.right && r.right > q.left && r.top < q.bottom && r.bottom > q.top }).map(e => e.id || e.outerHTML.slice(0, 80)),
          out: q.left < link.getBoundingClientRect().left + 40 || q.right > link.getBoundingClientRect().right
        }
      }, id)
      for (const id of ids) {
        const row = tab.locator("[id='" + id + "']")
        await row.scrollIntoViewIfNeeded()
        await tab.mouse.move(1000, 500)
        await tab.waitForTimeout(150)
        const was = await read(id)
        await row.hover({position: {x: 60, y: 8}})
        await tab.waitForTimeout(150)
        const now = await read(id)
        if (was.shows) misses.push(name + " " + id + " shows its buttons at rest")
        if (!now.shows) misses.push(name + " " + id + " shows no buttons under the pointer")
        if (was.places !== now.places) misses.push(name + " " + id + " moved")
        if (now.on.length) misses.push(name + " " + id + " lies on " + now.on.join(", "))
        if (now.out) misses.push(name + " " + id + " leaves its row")
      }
      // A row with all three.
      const id = await tab.evaluate(() => document.querySelector("#rail-scroll [data-offers='pin snooze archive']").id.replace("quick-", ""))
      const part = what => tab.locator("[id='" + (what ? "quick-" + what + "-" : "") + id + "']")
      const focused = () => tab.evaluate(() => document.activeElement.id)
      await part().scrollIntoViewIfNeeded()
      await part().hover({position: {x: 60, y: 8}})
      await tab.waitForTimeout(300)
      await shot("hover")
      await tab.mouse.move(1000, 500)
      await part().focus()
      for (const what of ["pin", "snooze", "archive"]) {
        await tab.keyboard.press("Tab")
        if (await focused() !== "quick-" + what + "-" + id) misses.push(name + " Tab reached " + await focused() + ", not " + what)
        if (what === "snooze") { await tab.waitForTimeout(200); await shot("focus") }
      }
      if (!(await read(id)).shows) misses.push(name + " shows no buttons for the keyboard")
      const said = await part("archive").getAttribute("aria-label")
      const label = await part().evaluate(row => row.querySelector("[data-name]").innerText.replace(/\s+/g, " ").trim())
      if (said !== "Archive: " + label) misses.push(name + " says " + said + " for " + label)

      await tab.keyboard.press("Shift+Tab")
      await tab.keyboard.press("Enter")
      await tab.locator("#rail-ctx-hour").waitFor()
      await tab.waitForTimeout(300)
      await shot("snooze")
      await tab.keyboard.press("Escape")
      await tab.locator("#rail-ctx-menu").waitFor({state: "detached"})
      await tab.waitForTimeout(200)
      if (await focused() !== "quick-snooze-" + id) misses.push(name + " Escape left focus on " + (await focused() || "nothing"))

      await part("archive").focus()
      await tab.keyboard.press("Enter")
      await tab.locator("#rail-ctx-archive-form").waitFor()
      await tab.waitForTimeout(400)
      await shot("archive")
      if (await focused() !== "rail-ctx-cancel") misses.push(name + " archive asks with focus on " + (await focused() || "nothing"))
      await tab.locator("#rail-ctx-cancel").click()
      await tab.locator("#rail-ctx-sheet").waitFor({state: "detached"})

      await tab.mouse.move(1000, 500)
      await part("pin").focus()
      await tab.keyboard.press("Enter")
      await tab.locator("#rail-pins [id='quick-unpin-" + id + "']").waitFor({state: "attached"})
      await tab.waitForTimeout(250)
      const lit = await tab.evaluate(id => document.getElementById(id).getAnimations().length, id)
      if (!lit) misses.push(name + " a new pin does not light")
      if (!(await focused()).endsWith(id)) misses.push(name + " a pin left focus on " + (await focused() || "nothing"))
      await shot("pinned")
      await part("unpin").focus()
      await tab.keyboard.press("Enter")
      await part("pin").waitFor({state: "attached"})
    } catch (error) {
      misses.push(name + ": " + error.message.slice(0, 400))
    }
    await context.close()
  }

  // The phone keeps the dots and draws none of these.
  const context = await page.context().browser().newContext({
    viewport: {width: 390, height: 844}, storageState: await page.context().storageState(), hasTouch: true, isMobile: true, colorScheme: "dark"
  })
  const tab = await context.newPage()
  await tab.goto(new URL("/threads", page.url()).href)
  await tab.waitForSelector(".phx-connected #threads-menus [data-row-menu]")
  await tab.waitForTimeout(700)
  if (await tab.locator(".o-row-quick").filter({visible: true}).count()) misses.push("The phone draws the buttons")
  await tab.screenshot({path: proof + "/wave26-phone.png"})
  await context.close()
  if (misses.length) throw Error(misses.join(" | "))
}
