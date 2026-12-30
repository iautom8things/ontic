// The Machine section of a thread's workbench (ontic.web.shell.req.host_telemetry), here and on a
// linked machine: one line while something waits, meters otherwise. It takes no room from the
// text, moves by itself in sight, and asks for nothing once the workbench is closed or an item
// is open.
async (page, {act}) => {
  const misses = [], storageState = await page.context().storageState()
  const dir = await page.evaluate(() => window.__onticProofDir || ".")
  const base = page.url(), section = "#thread-workbench[data-state=open] #thread-meters"

  await act("seed-machine-section")
  for (const look of ["light", "dark", "tokyo-night"]) {
    if (look === "tokyo-night") await act("look-tokyo-night")
    for (const [width, height] of [[1728, 1000], [1440, 900], [1324, 860], [390, 844]]) {
      const phone = width === 390, at = width + "-" + look
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme: look === "light" ? "light" : "dark", hasTouch: phone})
      tab.setDefaultTimeout(10000)
      tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
      const looks = []
      tab.on("websocket", ws => ws.on("framesent", ({payload}) => {
        const said = String(payload).match(/"event":"look".*?"on":(true|false)/)
        if (said) looks.push(said[1] === "true")
      }))
      const shot = name => tab.screenshot({path: dir + "/machine-" + name + "-" + at + ".png"})
      const go = async path => {
        await tab.goto(new URL(path, base).href)
        await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
        await tab.waitForTimeout(400)
      }
      const open = async () => {
        if (phone && !await tab.locator("#workbench-toggle").isVisible()) {
          await tab.locator("#thread-more-toggle").tap()
          await tab.locator("#thread-more-workbench").tap()
        } else await tab.locator("#workbench-toggle").click()
        await tab.locator("#thread-workbench[data-state=open]").waitFor()
      }
      const cpu = () => tab.locator(section + " [data-part=cpu] [role=meter]").getAttribute("aria-valuenow")
      const fits = async () => want(await tab.locator("#workbench-list").evaluate(el => el.scrollWidth <= el.clientWidth), "the list scrolls sideways")
      try {
        await go("/chat/lamp-room")
        want(await tab.locator("#thread").evaluate(el => parseFloat(getComputedStyle(el).marginInlineEnd)) === 0, "Machine alone took room from the text")
        want(!looks.includes(true), "the closed workbench asked for readings")
        await open()
        await tab.locator(section + " [data-instance=homebox]").waitFor()
        await tab.locator(section + " details li").first().waitFor()
        await tab.locator(section).getByText("Calm").waitFor()
        await fits()
        await tab.waitForTimeout(400)
        await shot("here")
        const button = await tab.locator("#thread-meters-compact").boundingBox()
        await tab.locator("#thread-meters-compact").click()
        await tab.locator("#thread-meters-line").waitFor()
        want(!await tab.locator(section + " [data-meters]").count(), "Compact left the meters")
        want(button.y === (await tab.locator("#thread-meters-compact").boundingBox()).y, "Compact moved under the pointer")
        await shot("compact")
        await tab.locator("#thread-meters-compact").click()
        await tab.locator(section + " [data-meters]").waitFor()

        if (width === 1440 && look === "light") {
          const first = await cpu()
          await tab.waitForFunction(was => document.querySelector("#thread-meters [data-part=cpu] [role=meter]").ariaValueNow !== was, first, {timeout: 12000})
          await tab.locator("#workbench-close").click()
          await tab.waitForTimeout(600)
          want(looks.at(-1) === false, "the closed workbench still asks for readings")
        }

        looks.length = 0
        await go("/instances/sparebox/chat/triage-pm?workbench=all")
        // The one thing that waits opens by itself, and the hidden list asks for nothing.
        await tab.locator("#workbench-back").waitFor()
        want(!looks.includes(true), "a hidden section asked for readings")
        await tab.locator("#workbench-back").click()
        await tab.locator(section + " [data-instance=sparebox]").waitFor()
        await tab.locator("#thread-meters-line").waitFor()
        want(await tab.locator("#workbench-rows").isVisible(), "what waits is not there")
        await tab.locator(section).getByText("High pressure").waitFor()
        want(await tab.locator(section + " h3").evaluate(el => [...el.parentElement.querySelectorAll("*")].every(e => e.scrollWidth <= e.clientWidth || getComputedStyle(e).overflow === "visible")), "the machine's name or state is cut")
        await fits()
        await tab.waitForTimeout(400)
        await shot("waits")
        await tab.locator("#thread-meters-compact").click()
        await tab.locator(section + " details li").first().waitFor()
        await tab.locator("#thread-meters").scrollIntoViewIfNeeded()
        await fits()
        await shot("linked")
        await tab.locator("#workbench-rows [phx-click=show]").first().click()
        await tab.locator("#workbench-back").waitFor()
        await tab.waitForTimeout(600)
        want(looks.at(-1) === false, "an open item leaves the hidden section asking")
      } catch (error) {
        misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
        await shot("miss").catch(() => {})
      }
      await tab.close()
    }
    if (look === "tokyo-night") await act("look-back")
  }
  if (misses.length) throw new Error(misses.join("; "))
}
