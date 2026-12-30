// The running turn's plan is one line over the work row, opens on the step the agent is on, says
// in words what failed, and goes with its turn (ontic.web.threads.req.plan_bar), also in a
// thread of a linked machine (ontic.web.threads.req.linked_plan).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-plan")
  const views = [[1440, 900, "dark"], [390, 844, "light"]]
  for (const linked of [false, true]) for (const [width, height, colorScheme] of views) {
    const chat = new URL(linked ? "/instances/sparebox/chat/import-log-" + width : "/chat/tide-table", page.url()).href
    const phone = width === 390
    const say = (ok, what) => { if (!ok) misses.push((linked ? "linked " : "") + width + " " + what) }
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState, colorScheme, hasTouch: phone, reducedMotion: "reduce"
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(width + " page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.waitForTimeout(300)
      await tab.screenshot({path: proof + "/plan-" + (linked ? "linked-" : "") + name + "-" + width + ".png"})
    }
    try {
      await tab.goto(chat)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      const turn = act(linked ? "linked-plan" : "plan-turn")
      const bar = tab.locator("#thread-plan-bar"), toggle = tab.locator("#thread-plan-bar-toggle")
      const list = tab.locator("#thread-plan-bar-list")
      await bar.waitFor()
      say(!await list.isVisible(), "it opened by itself")
      say((await toggle.innerText()).startsWith("Step 10 of 14"), "line: " + await toggle.innerText())
      if (phone) say((await toggle.boundingBox()).height >= 44, "the fold is " + (await toggle.boundingBox()).height + " px high")
      await shot("1-folded")
      await toggle.click()
      await list.waitFor()
      await tab.waitForTimeout(400)
      const seen = await list.evaluate(el => {
        const box = el.getBoundingClientRect(), step = el.querySelector("[data-status=in_progress]").getBoundingClientRect()
        return {part: box.height / innerHeight, inside: step.top >= box.top && step.bottom <= box.bottom, scrolls: el.scrollHeight > el.clientHeight,
          wide: document.documentElement.scrollWidth - innerWidth}
      })
      say(seen.scrolls && seen.part <= .42, "the list takes " + seen.part.toFixed(2) + " of the screen")
      say(seen.inside, "the step the agent is on is out of view")
      say(seen.wide <= 0, "it scrolls sideways")
      await shot("2-open")
      await tab.waitForFunction(() => document.getElementById("thread-plan-bar-toggle")?.innerText.includes("12 of 14 done, 1 failed, 1 skipped"))
      say(await list.isVisible(), "a new list folded it")
      await list.evaluate(el => { el.scrollTop = el.scrollHeight })
      await shot("3-settled")
      await turn
      await bar.waitFor({state: "detached"})
      if (!linked) {
        // The turn is over: its line says how far it got and opens the list.
        const line = tab.locator("[data-entry=run] a[id$=-evidence]").last()
        await line.waitFor()
        const words = await line.innerText()
        say(/Plan 12 of 14/.test(words), "the line says " + words)
        await shot("4-line")
        await line.click()
        await tab.locator("#activity-plan li").first().waitFor()
        say(await tab.locator("#activity-plan li").count() === 14, "the drawer lacks steps")
        await tab.waitForTimeout(400)
        await shot("5-drawer")
      }
    } catch (error) { say(false, error.message.slice(0, 300)) }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
