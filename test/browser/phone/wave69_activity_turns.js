// Activity by turn (ontic.web.threads.req.activity_turns): the newest turn open with its steps, each
// older one as a line that leads to it and back, at rest and at work, here, linked and on the phone.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-tide-desk")
  const sizes = [["desk", 1440, 900], ["phone", 390, 844], ["narrow", 320, 700]]
  const places = [["here", "/chat/tide-desk"], ["linked", "/instances/sparebox/chat/tide-far"]]

  for (const work of [false, true]) {
    if (work) await act("tide-desk-works")
    for (const colorScheme of ["dark", "light"]) for (const [size, width, height] of sizes) {
      const phone = size !== "desk"
      const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, isMobile: phone && page.context().browser().browserType().name() !== "firefox"})
      tab.setDefaultTimeout(10000)
      tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
      const el = selector => tab.locator(selector)
      for (const [where, path] of work ? places.slice(0, 1) : places) {
        const at = [work ? "work" : "rest", where, size, colorScheme].join("-")
        const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
        const shot = async name => { await tab.waitForTimeout(500); await tab.screenshot({path: proof + "/turns-" + name + "-" + at + ".png"}) }
        const fits = async what => {
          const wide = await el("#inspector-work, #evidence-drawer, #thread-inspector").evaluateAll(all => all.filter(el => el.scrollWidth > el.clientWidth + 1).map(el => el.id))
          want(!wide.length, what + " is wider than its card: " + wide)
        }
        try {
          await tab.goto(new URL(path, page.url()).href)
          await el(".phx-connected #entries[data-thread-ready=true]").waitFor({state: "attached"})
          await tab.waitForTimeout(600)
          if (where === "linked") await tab.evaluate(() => liveSocket.js().patch(location.pathname + "?evidence=overview"))
          else await tab.evaluate(() => liveSocket.execJS(document.getElementById("thread"), JSON.stringify([["push", {event: "inspect_tab", value: {tab: "work"}}]])))
          await el("#activity-turns [id^=evidence-work-]").first().waitFor()
          const title = await el("#activity-turns-title").innerText()
          want(title.startsWith(work ? "This turn" : "Latest turn"), "the turns begin with " + title)
          want(await el("#activity-turns [id^=evidence-work-] [id^=call-]").count() > 0, "the newest turn has no steps")
          const lines = el("#activity-older > li > a")
          want(await lines.count() > 0, "there are no older turns")
          want(await lines.count() === (work ? 3 : 2), "there are " + await lines.count() + " older turns")
          if (where === "here") want((await el("#activity-older").innerText()).match(/Ran the table tests\s+.* · 2 steps · 1 failed · 15s/), "no line names the tests that failed and counts the steps")
          if (phone) for (const h of await lines.evaluateAll(all => all.map(el => el.getBoundingClientRect().height))) want(h >= 44, "a line is " + h + " px high")
          if (work) {
            const row = await el("[id^=insp-helper-]").first().innerText()
            for (const part of ["Open thread", "Stop"]) want(row.includes(part), "the helper's row has no " + part + ": " + row)
            want(/\d+:\d\d|\d+s/.test(await el("[id^=insp-helper-clock-]").first().innerText()), "the helper's row has no clock: " + row)
          }
          await fits("the list")
          await shot("1-list")
          const line = lines.first(), turn = (await line.getAttribute("id")).replace("activity-turn-", "")
          await line.click()
          await el("#evidence-all").waitFor()
          want(new URL(tab.url()).searchParams.get("evidence") === turn, "the line leads to " + tab.url())
          await el("#evidence-work [id^=call-]:visible").first().waitFor()
          await fits("the turn")
          await shot("2-older")
          await el("#evidence-all").click()
          await el("#activity-turns").waitFor()
          await el("#activity-turn-open").click()
          await el("#evidence-all").waitFor()
          await el("#evidence-all").click()
          await el("#activity-earlier").click()
          await el("#turn-index[data-state=open]").waitFor()
          await shot("3-earlier")
          await tab.keyboard.press("Escape")
          await el("#turn-index[data-state=closed]").waitFor({state: "attached"})
          await tab.waitForTimeout(500)
          want(await el("#activity-turns").isVisible(), "Activity is gone after the turn index")
          await shot("4-after")
        } catch (error) { misses.push(at + " " + error.message.slice(0, 300)); await shot("miss").catch(() => {}) }
      }
      await tab.close()
    }
  }
  if (misses.length) throw new Error(misses.join("\n"))
}
