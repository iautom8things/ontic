// The caret at the right end of the sidebar's focus row folds the machines away and brings them
// back (ontic.web.shell.req.machine_strip). It adds no height, a reload never flashes the lines, the
// machine that filters the threads keeps its line, and the fold changes neither filter nor threads.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  const want = (ok, why) => { if (!ok) throw Error(why) }
  for (const [name, scheme, rail] of [["dark", "dark"], ["light", "light"], ["narrow", "dark", "260"]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width: 1440, height: 900}, storageState: await page.context().storageState(), colorScheme: scheme
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => error.message.startsWith("ResizeObserver loop") || misses.push(name + " page error: " + error.message.slice(0, 200)))
    // How many lines show in each frame from the first one on.
    await tab.addInitScript(rail => {
      if (rail) localStorage.setItem("ontic:rail-width", rail)
      window.lines = []
      const look = () => {
        const strip = document.getElementById("rail-machines")
        if (strip) window.lines.push([...strip.children].filter(line => line.checkVisibility()).length)
        requestAnimationFrame(look)
      }
      requestAnimationFrame(look)
    }, rail)
    const caret = tab.locator("#rail-machines-toggle"), spare = tab.locator("#rail-machines-pick-sparebox")
    const shot = what => tab.screenshot({path: proof + "/wave55-" + what + "-" + name + ".png"})
    const settle = () => tab.waitForTimeout(350)
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #rail-machines-toggle")
      await settle()
    }
    const look = () => tab.evaluate(() => {
      const caret = document.getElementById("rail-machines-toggle"), box = caret.getBoundingClientRect()
      const row = document.getElementById("domain-switch").getBoundingClientRect()
      const head = document.getElementById("rail-head").getBoundingClientRect()
      return {
        lines: [...document.getElementById("rail-machines").children].filter(line => line.checkVisibility()).length,
        threads: [...document.querySelectorAll("#rail-scroll [data-thread-row]")].map(row => row.id).join(),
        top: document.getElementById("rail-scroll").getBoundingClientRect().top,
        says: caret.getAttribute("aria-label") + " " + caret.getAttribute("aria-expanded"),
        level: Math.abs(box.top + box.height / 2 - row.top - row.height / 2) < 2,
        inside: box.right <= head.right && box.left >= row.right - 4
      }
    })
    const kept = () => tab.evaluate(() => localStorage.getItem("ontic:rail-machines-fold"))
    // Another page and a reload draw `count` lines in every frame.
    const steady = async (count, what) => {
      for (const go of [() => open("/workers"), async () => { await tab.reload(); await tab.waitForSelector(".phx-connected #rail-machines-toggle"); await settle() }]) {
        await go()
        const seen = await tab.evaluate(() => [...new Set(window.lines)])
        want(seen.join() === String(count), what + " drew " + seen + " lines")
      }
    }
    try {
      await act("sparebox-back")
      await open("/projects")
      const start = await look()
      want(start.lines >= 2 && start.says === "Hide machines true", "It starts as " + JSON.stringify(start))
      want(start.level && start.inside, "The caret stands off its row: " + JSON.stringify(start))
      await shot("open")

      await caret.click()
      await tab.mouse.move(900, 600)
      await settle()
      const folded = await look()
      want(folded.lines === 0 && folded.says === "Show machines false", "Folded: " + JSON.stringify(folded))
      want(folded.threads === start.threads, "The fold changed the threads")
      want(start.top - folded.top >= 28 * start.lines, "The threads moved up " + (start.top - folded.top) + " px")
      want(await kept() === "folded", "The fold is not kept")
      await shot("folded")
      await steady(0, "Folded, a page")

      // A patch from the server brings no line and no old label back.
      await tab.locator("#rail-filter-all").click()
      await settle()
      const patched = await look()
      want(patched.lines === 0 && patched.says === "Show machines false", "After a patch: " + JSON.stringify(patched))
      await tab.locator("#rail-filter-inbox").click()

      await act("sparebox-away")
      await settle()
      want((await look()).lines === 0, "A machine that went offline shows while folded")
      await caret.focus()
      await tab.keyboard.press("Enter")
      await settle()
      want(await tab.locator("#rail-machines-offline").isVisible(), "The offline line did not come back")
      await tab.keyboard.press("Space")
      await settle()
      want((await look()).lines === 0, "Space did not fold the offline line")
      want(await caret.evaluate(e => e.matches(":focus-visible") && getComputedStyle(e).outlineStyle !== "none"), "No focus ring")
      await act("sparebox-back")
      await settle()

      await caret.click()
      await spare.click()
      await tab.locator("#rail-machines-pick-sparebox[aria-pressed=true]").waitFor()
      await settle()
      const picked = await look()
      await caret.click()
      await tab.mouse.move(900, 600)
      await settle()
      const one = await look()
      want(one.lines === 1 && await spare.isVisible(), "The picked machine's line left")
      want(one.threads === picked.threads, "The fold changed the filter")
      await shot("picked")
      await tab.locator("#rail-machines-load-sparebox").click()
      await tab.locator("#rail-machines-sheet-sparebox").waitFor()
      await tab.keyboard.press("Escape")
      await spare.click()
      await spare.waitFor({state: "hidden"})

      await caret.click()
      await settle()
      const back = await look()
      want(back.lines === start.lines && back.top === start.top && await kept() === null, "Open again: " + JSON.stringify(back))
      await tab.locator("#rail-machines-load-sparebox").click()
      await tab.locator("#rail-machines-sheet-sparebox").waitFor()
      await tab.keyboard.press("Escape")
      await steady(start.lines, "Open, a page")
    } catch (error) {
      misses.push(name + ": " + error.message.slice(0, 400))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
