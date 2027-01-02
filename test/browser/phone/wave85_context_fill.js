// How full the context is, in the workbench and in Logs (ontic.web.threads.req.context_fill), with two
// cards beside each other and on the phone. A card clips what is wider than it, so each box is measured.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-context-fill")
  const id = n => "01a2c000-0000-7000-8000-00000000085" + n
  const cases = {calm: [0, "108k / 200k", "54% full"], total: [1, "215k / 256k", "84% full"], near: [2, "243k / 258k", "94% full"], million: [3, "1M / 1M", "100% full"], unknown: [4, "142k used", "142,300 tokens"], fresh: [5, "After the first reply", "After the first reply"]}
  const tones = {calm: "quiet", total: "ink", near: "stuck", million: "stuck"}

  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, isMobile: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    const el = selector => tab.locator(selector)
    for (const [name, [n, short, full]] of Object.entries(cases)) for (const linked of name === "calm" && !phone ? [false, true] : [false]) {
      const at = [name, linked ? "linked" : "here", width, colorScheme].join("-")
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      const fits = async (part, card) => {
        const wide = await el(part).evaluate((part, card) => {
          const edge = part.closest(card).getBoundingClientRect()
          return [part, ...part.querySelectorAll("*")].filter(el => {
            const box = el.getBoundingClientRect()
            return box.right > edge.right || box.left < edge.left || (!el.childElementCount && box.width > 1 && el.scrollWidth > el.clientWidth + 1 && getComputedStyle(el).display !== "inline")
          }).map(el => el.id || el.tagName + " " + el.textContent.trim().slice(0, 30))
        }, card)
        want(!wide.length, part + " passes " + card + ": " + wide.slice(0, 5).join(", "))
      }
      try {
        await tab.goto(new URL((linked ? "/instances/sparebox" : "") + "/chat/" + id(n) + "?workbench=all", page.url()).href)
        await el("#thread-workbench[data-state=open] #workbench-context").waitFor()
        if (!phone && !await tab.evaluate(() => "pair" in document.documentElement.dataset)) await el("#workbench-cards").click()
        await tab.waitForTimeout(600)
        if (!phone) want(await tab.evaluate(() => "pair" in document.documentElement.dataset), "there are not two cards")
        want((await el("#workbench-context").innerText()).replace(/\s+/g, " ").includes(short), "the row does not say " + short)
        const first = await el("#workbench-context").evaluate(part => [...part.parentElement.querySelectorAll("section")].filter(el => el.checkVisibility())[0] === part)
        want(first, "a section stands over it")
        const toggle = el("#workbench-context-toggle")
        want(await toggle.count() === (name === "fresh" ? 0 : 1), "the row opens where it should not, or the reverse")
        if (name !== "fresh") {
          const box = await toggle.boundingBox()
          want(box.height >= 44, "the row is " + box.height + " px high")
          await toggle.click()
          await el("#workbench-context-parts").waitFor()
          const rows = await el("#workbench-context-parts").evaluate(part => {
            const card = part.parentElement.parentElement, list = getComputedStyle(card)
            return {left: part.querySelector("dt").getBoundingClientRect().left - card.getBoundingClientRect().left - parseFloat(list.paddingLeft), right: [...new Set([...part.querySelectorAll("dd")].map(el => Math.round(el.getBoundingClientRect().right)))].length}
          })
          want(Math.abs(rows.left) < 1 && rows.right === 1, "its rows do not stand in line: " + JSON.stringify(rows))
        }
        const meter = el("#workbench-context-meter")
        want(await meter.count() === (tones[name] ? 1 : 0), "the meter is there without a window, or the reverse")
        if (tones[name]) {
          want(await meter.getAttribute("data-tone") === tones[name], "the meter has the tone " + await meter.getAttribute("data-tone"))
          want((await meter.boundingBox()).height === 3, "the track is not 3 px high")
          const tick = meter.locator("[data-mark]")
          want(await tick.count() === (["calm", "million"].includes(name) ? 1 : 0), "the tick is wrong")
          if (await tick.count()) { const box = await tick.boundingBox(); want(box.width === 1 && box.height === 9, "the tick is " + JSON.stringify(box)) }
        }
        await fits("#workbench-context", "#thread-workbench")
        await tab.screenshot({path: proof + "/context-workbench-" + at + ".png"})

        await tab.evaluate(() => liveSocket.execJS(document.getElementById("thread"), JSON.stringify([["push", {event: "inspect_tab", value: {tab: "context"}}]])))
        await el("#context-window").waitFor()
        await tab.waitForTimeout(500)
        const said = (await el("#context-window").innerText()).replace(/\s+/g, " ")
        want(said.includes(full), "Logs does not say " + full + ": " + said)
        if (name === "million") {
          want(/[A-Z][a-z]{2} 11:36/.test(said), "Logs does not say when: " + said)
          // The longest day a time here could name.
          await el("#context-window-at").evaluate(el => { el.textContent = "Yesterday 11:36\u00a0AM" })
        }
        for (const part of ["#context-window", "#context-total"]) await fits(part, "#thread-inspector")
        await tab.screenshot({path: proof + "/context-logs-" + at + ".png"})
      } catch (error) {
        misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
        await tab.screenshot({path: proof + "/context-miss-" + at + ".png"}).catch(() => {})
      }
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("\n"))
}
