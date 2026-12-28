// Back to /artifacts from another page lands on the row they left, with as many rows loaded,
// whether this machine or a linked one made it. A new visit starts at the top.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1694, 1022], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "dark"
    })
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    const rows = () => tab.locator("[id^=library-row-]").count()
    const row = name => tab.locator("[id^=library-row-]").filter({has: tab.getByText(name, {exact: true})})
    const at = name => row(name).evaluate(e => Math.round(e.getBoundingClientRect().top))
    const top = () => tab.evaluate(() => document.querySelector("#main").scrollTop)
    const near = (got, want, what) => { if (Math.abs(got - want) > 2) misses.push(width + " " + what + ": " + got + ", not " + want) }
    const open = async () => {
      await tab.goto(new URL("/artifacts?q=dock+log", page.url()).href)
      await tab.locator("#library-linked-reading").waitFor({state: "detached"})
      await row("Dock log 1").waitFor()
      while (await rows() < 110) {
        const before = await rows()
        await tab.locator("#library-more").click()
        await tab.waitForFunction(n => document.querySelectorAll("[id^=library-row-]").length > n, before)
      }
    }
    try {
      for (const name of ["Dock log 50", "Dock log of sparebox 52"]) {
        await open()
        await row(name).evaluate(e => e.scrollIntoView({block: "center"}))
        await tab.waitForTimeout(300)
        const was = await at(name)

        // From the drawer to another page and back, and the drawer closed.
        await row(name).locator("[data-row-link]").click()
        await tab.locator("#library-sheet").waitFor()
        const go = tab.locator("#artifact-go-to-turn")
        if (name.includes("sparebox")) await go.click()
        else await tab.evaluate(() => liveSocket.js().navigate("/projects"))
        await tab.waitForURL(url => url.pathname !== "/artifacts")
        await tab.waitForTimeout(800)
        await tab.goBack()
        await tab.locator("#library-sheet").waitFor()
        await row(name).waitFor({state: "attached"})
        await tab.waitForTimeout(1000)
        near(await at(name), was, name + " after Back")
        if (await rows() < 100) misses.push(width + " only " + await rows() + " rows after Back")
        await tab.screenshot({path: proof + "/wave20-drawer-" + width + ".png"})
        await tab.locator("#library-sheet-close").click()
        await tab.locator("#library-sheet").waitFor({state: "detached"})
        await tab.waitForTimeout(500)
        near(await at(name), was, name + " after Close")
        await tab.screenshot({path: proof + "/wave20-" + (name.includes("sparebox") ? "linked" : "own") + "-" + width + ".png"})

        // Straight from the page, then Back and Forward and Back again.
        await tab.evaluate(() => liveSocket.js().navigate("/projects"))
        await tab.waitForURL("**/projects")
        await tab.waitForTimeout(800)
        for (const what of ["Back", "Back once more"]) {
          await tab.goBack()
          await row(name).waitFor({state: "attached"})
          await tab.waitForTimeout(1000)
          near(await at(name), was, name + " " + what)
          await tab.goForward()
          await tab.waitForURL("**/projects")
          await tab.waitForTimeout(800)
        }

        await tab.evaluate(() => liveSocket.js().navigate("/artifacts?q=dock+log"))
        await row("Dock log 1").waitFor()
        await tab.waitForTimeout(1000)
        near(await top(), 0, "a new visit")
      }
      // The row they left is gone and so are the rows before it: one try, and the page stays
      // at its top.
      let presses = 0
      tab.on("websocket", ws => ws.on("framesent", ({payload}) => { if (String(payload).includes('"event":"more"')) presses++ }))
      await tab.goto(new URL("/artifacts?q=dock+gone+" + width, page.url()).href)
      await row("Dock log of sparebox 1").waitFor()
      await tab.locator("#library-more").click()
      await row("Dock log of sparebox 58").evaluate(e => e.scrollIntoView({block: "center"}))
      await tab.waitForTimeout(300)
      await tab.evaluate(() => liveSocket.js().navigate("/projects"))
      await tab.waitForURL("**/projects")
      await tab.waitForTimeout(800)
      presses = 0
      await tab.goBack()
      await row("Dock log of sparebox 1").waitFor()
      await tab.waitForTimeout(3000)
      if (presses !== 1) misses.push(width + " pressed Show more " + presses + " times for a row that is gone")
      near(await top(), 0, "a row that is gone")
    } catch (error) {
      misses.push(width + ": " + error.message.slice(0, 400))
      await tab.screenshot({path: proof + "/wave20-failed-" + width + ".png"})
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
