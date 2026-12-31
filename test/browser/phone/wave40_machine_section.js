// The Machine section of a thread's workbench (ontic.web.shell.req.machine_section), here and on
// a linked machine: one line while something waits, the last 10 minutes otherwise. Looking back
// moves nothing and asks the server nothing. It follows the machine in sight, and asks for nothing
// once the workbench is closed or an item is open.
async (page, {act}) => {
  const misses = [], storageState = await page.context().storageState()
  const dir = await page.evaluate(() => window.__onticProofDir || ".")
  const base = page.url(), section = "#thread-workbench[data-state=open] #thread-meters"

  await act("seed-machine-section")
  for (const look of ["light", "dark", "tokyo-night"]) {
    if (look === "tokyo-night") await act("look-tokyo-night")
    for (const [width, height] of [[1728, 1000], [1440, 900], [1324, 860], [390, 844]]) {
      const phone = width === 390, stands = width >= 1440, at = width + "-" + look
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme: look === "light" ? "light" : "dark", hasTouch: phone})
      tab.setDefaultTimeout(10000)
      tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
      const looks = []
      let sent = 0
      tab.on("websocket", ws => ws.on("framesent", ({payload}) => {
        if (!/"heartbeat"|"look"/.test(String(payload))) sent++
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
      const heights = () => tab.locator(section + " [data-columns=cpu] [data-run]").evaluate(run => [...run.children].map(el => el.childElementCount))
      const newest = () => tab.locator(section + " [data-lanes]").evaluate(el => el.closest(".o-load").querySelector("[data-columns=cpu] [data-run]").lastChild.innerHTML)
      const fits = async () => want(await tab.locator("#workbench-list").evaluate(el => el.scrollWidth <= el.clientWidth), "the list scrolls sideways")
      try {
        await go("/chat/lamp-room")
        if (stands) await tab.locator("#thread-workbench[data-state=open]").waitFor()
        else {
          want(!looks.includes(true), "the closed workbench asked for readings")
          await open()
        }
        await tab.locator(section + " [data-instance=homebox]").waitFor()
        await tab.locator(section + " [data-agent]").first().waitFor()
        await tab.locator(section).getByText("Calm", {exact: true}).waitFor()
        await tab.waitForFunction(at => document.querySelector(at + " [data-columns=cpu] [data-run] i"), section)
        const drawn = await heights()
        want(drawn.length === 40 && drawn.filter(n => n === 3).length >= 38, "the last 10 minutes are not there: " + drawn)
        await fits()
        await tab.waitForTimeout(400)
        await shot("here")

        const lanes = tab.locator(section + " [data-lanes]")
        await lanes.scrollIntoViewIfNeeded()
        const box = await lanes.boundingBox(), tall = (await tab.locator(section).boundingBox()).height
        const said = () => lanes.getAttribute("aria-valuetext"), before = sent
        if (phone) await tab.touchscreen.tap(box.x + box.width * .3, box.y + 60)
        else await tab.mouse.move(box.x + box.width * .3, box.y + 60)
        if (!phone) {
          await tab.locator(section + " [data-then=verdict] strong").waitFor()
          want(/min ago/.test(await tab.locator(section + " [data-then=verdict]").innerText()), "the verdict does not go back")
          want(/^\d/.test(await said()), "a screen reader hears nothing of the column: " + await said())
          want((await tab.locator(section).boundingBox()).height === tall, "looking back moved the section")
          want(await tab.locator(section + " [data-then=cpu-share]").getAttribute("data-tone") === "quiet", "a figure of then has the color of now")
          const blue = await tab.locator(section + " [data-then=key] span span").first().innerText()
          want((await tab.locator(section + " [data-agent][data-lead]").innerText()).startsWith(blue), "the key and the rows name two agents")
          await shot("back")
          await tab.mouse.move(2, 2)
          want(/^Now/.test(await said()), "it stays in the past")
        }
        await lanes.focus()
        await tab.keyboard.press("ArrowLeft")
        await tab.keyboard.press("ArrowLeft")
        want(await lanes.getAttribute("aria-valuenow") === "37", "the arrow keys do not go back")
        await tab.keyboard.press("End")
        want(/^Now/.test(await said()), "End does not come back to now")
        want(sent === before, "looking back asked the server " + (sent - before) + " times")
        await lanes.blur()
        // From the top, since a shorter list cannot stay scrolled as far.
        await tab.locator("#workbench-list").evaluate(el => { for (let up = el; up; up = up.parentElement) up.scrollTop = 0 })
        const button = await tab.locator("#thread-meters-compact").boundingBox()
        await tab.locator("#thread-meters-compact").click()
        await tab.locator("#thread-meters-line").waitFor()
        want(!await tab.locator(section + " [data-meters]").count(), "Compact left the meters")
        want(button.y === (await tab.locator("#thread-meters-compact").boundingBox()).y, "Compact moved under the pointer")
        await shot("compact")
        await tab.locator("#thread-meters-compact").click()
        await tab.locator(section + " [data-meters]").waitFor()

        if (width === 1440 && look === "light") {
          // A long verdict keeps the agent's name and moves nothing below it.
          const top = async () => (await lanes.boundingBox()).y - (await tab.locator(section).boundingBox()).y, calm = await top()
          await act("machine-trouble")
          await go("/chat/lamp-room")
          const name = tab.locator(section + " .o-load-says .o-load-name").first()
          await tab.locator(section).getByText("Work waits for memory").waitFor()
          want(await name.evaluate(el => el.clientWidth) >= 130, "the verdict cuts the agent's name short")
          want(Math.abs(await top() - calm) < 1, "a long verdict moves the charts")
          await shot("trouble")
          await act("machine-calm")
          await go("/chat/lamp-room")
          await tab.locator(section + " [data-agent]").first().waitFor()

          const first = await newest()
          await tab.waitForFunction(was => document.querySelector("#thread-meters [data-columns=cpu] [data-run]").lastChild.innerHTML !== was, first, {timeout: 20000})
          await tab.locator("#inspector-toggle").click()
          await tab.waitForTimeout(900)
          want(looks.at(-1) === false, "under the Inspector it still asks for readings")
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
        await tab.locator(section + " [data-pressure=stuck]").getByText("Waits for memory").waitFor()
        want(await tab.locator(section + " h3").evaluate(el => [...el.parentElement.querySelectorAll("*")].every(e => e.scrollWidth <= e.clientWidth || getComputedStyle(e).overflow === "visible")), "the machine's name or state is cut")
        await fits()
        await tab.waitForTimeout(400)
        await shot("waits")
        await tab.locator("#thread-meters-compact").click()
        await tab.locator(section + " [data-agent]").first().waitFor()
        await tab.locator("#thread-meters").scrollIntoViewIfNeeded()
        await fits()
        await shot("linked")
        await tab.locator("#workbench-rows [phx-click=show]").first().click()
        await tab.locator("#workbench-back").waitFor()
        await tab.waitForTimeout(600)
        want(looks.at(-1) === false, "an open item leaves the hidden section asking")

        if (look === "light") for (const when of ["early", "late"]) {
          // The words under the charts keep apart, also where the mark stands at an end.
          await act("machine-busy-" + when)
          await go("/chat/lamp-room?workbench=all")
          if (await tab.locator("#workbench-back").isVisible()) await tab.locator("#workbench-back").click()
          if (await tab.locator("#thread-meters-compact").innerText() === "Expand") await tab.locator("#thread-meters-compact").click()
          const axis = tab.locator(section + " [data-axis]")
          await axis.getByText(/^busy since/).waitFor()
          const spans = await axis.locator("span").evaluateAll(all => all.map(el => [el.textContent, el.getBoundingClientRect().left, el.getBoundingClientRect().right]).sort((a, b) => a[1] - b[1]))
          want(spans.every((one, i) => !i || one[1] - spans[i - 1][2] >= 8), when + ": the words under the charts meet: " + JSON.stringify(spans))
          await axis.scrollIntoViewIfNeeded()
          await shot("busy-" + when)
          await act("machine-calm")
        }

        if (width === 1440 || phone) {
          // One that sends its history has it at once, and keeps it out of reach.
          const there = async ways => {
            await act("sparebox-history" + ways)
            await go("/instances/sparebox/chat/triage-pm?workbench=all")
            if (await tab.locator("#workbench-back").isVisible()) await tab.locator("#workbench-back").click()
            await tab.locator(section + " [data-instance=sparebox]").waitFor()
            if (await tab.locator("#thread-meters-compact").innerText() === "Expand") await tab.locator("#thread-meters-compact").click()
            await tab.waitForFunction(at => document.querySelectorAll(at + " [data-columns=cpu] [data-run] > :not([data-none])").length === 40, section)
          }
          const key = () => tab.locator(section + " .o-load-key-now").innerText()
          await there("")
          want(/3 others/.test(await key()), "the key does not count the others: " + await key())
          await tab.locator("#thread-meters-lanes").scrollIntoViewIfNeeded()
          await shot("there")
          await act("sparebox-away")
          await tab.locator(section).getByText("Offline").waitFor()
          want(/The figures are from then/.test(await tab.locator(section).innerText()), "offline does not say from when it is")
          want(!await tab.locator(section + " .o-load-waits u, " + section + " [data-tone=stuck]").count(), "a machine out of reach alarms")
          await tab.waitForTimeout(600)
          await shot("offline")
          await act("sparebox-back")

          await there("-work")
          want(!/Paint the pier/.test(await tab.locator(section).innerHTML()), "a link for work names a personal agent")
          want(/others/.test(await key()) && !/\d others?/.test(await key()), "others says a number over a link for work: " + await key())
          want(parseFloat((await key()).match(/others\s*([\d.]+)/)?.[1]) < 10, "others holds what the link may not know: " + await key())
          await shot("work-link")
          await act("sparebox-no-history")
        }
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
