// The workbench's Lineage: up to who started the thread, down to what it started, on this machine
// and a linked one, and in the same place after each tap (ontic.web.threads.req.lineage).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-lineage")
  const chat = new URL("/chat/harbor-crew", page.url()).href
  const list = "#thread-workbench[data-state=open] #workbench-lineage"

  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1440, 900], [1248, 800], [390, 844]]) {
    const phone = width === 390, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/lineage-" + name + "-" + at + ".png"})
    }
    // A thread with a question opens on that question, and All items leads to its list.
    const open = async asks => {
      if (phone && !asks) {
        // The header's one way to the panel is there also with nothing waiting.
        await tab.locator("#workbench-toggle").tap()
      } else if (phone || !asks) await tab.locator("#workbench-toggle:visible, #panel-tabs-work").first().click()
      if (asks) await tab.locator("#thread-workbench[data-state=open] #workbench-back").click()
      await tab.locator(list).waitFor()
    }
    const width_of = what => tab.locator(what).evaluate(el => el.getBoundingClientRect().width)
    try {
      await tab.goto(chat)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await tab.waitForTimeout(500)
      await act("lineage-turn")
      await tab.locator("#entries article").first().waitFor({state: "attached"})
      await open()
      const row = tab.locator("#lineage-native button", {hasText: "Compare both rotas"})
      await row.waitFor()
      await tab.waitForTimeout(500)
      const top = (await row.boundingBox()).y
      await row.click()
      await tab.getByText("Only the third week differs.").waitFor()
      want((await row.boundingBox()).y === top, "the row moved as it opened")
      want(new URL(tab.url()).pathname === "/chat/harbor-crew", "a native subagent led away")
      // One that runs stands here alone, and its transcript opens from here.
      const crew = tab.locator("#lineage-native button[aria-controls]", {hasText: "Read the crew lists"}).first()
      await crew.click()
      await tab.locator("#lineage-native [id$='-more'] p", {hasText: /^\s*Reading/}).first().waitFor()
      want(!await tab.locator("#subagent-strip, #helper-waits").count(), "the thread has a row for what runs")
      want(!await tab.locator("#thread-col", {hasText: "Read the crew lists"}).count(), "the thread names a running subagent")
      const inside = () => tab.locator("#lineage-native").evaluate(el => {
        const sheet = el.closest("#workbench-list").getBoundingClientRect()
        return [...el.querySelectorAll("*")].every(child => child.getBoundingClientRect().right <= sheet.right + 1)
      })
      want(await inside(), "a native subagent's row reaches past the list")
      await shot("1-chat")
      const opens = tab.locator("#lineage-native a", {hasText: "Open transcript"}).first()
      if (phone) want((await opens.boundingBox()).height >= 44, "Open transcript is too low for a finger")
      if (width === 1440) {
        await tab.setViewportSize({width: 1324, height})
        await tab.waitForTimeout(600)
        if (!await tab.locator("#thread-workbench[data-state=open]").count()) await tab.locator("#workbench-toggle").click()
        await tab.locator("#workbench-cards").click()
        await tab.locator("#thread-inspector").waitFor()
        await tab.waitForTimeout(900)
        want(await inside(), "a native subagent's row reaches past the card of a pair")
        await shot("1-pair")
        await tab.locator("#workbench-cards").click()
        await tab.locator("#thread-inspector").waitFor({state: "detached"})
        await tab.setViewportSize({width, height})
        await tab.waitForTimeout(600)
      }
      await opens.click()
      await tab.locator("#subagent-drawer-title", {hasText: "Read the crew lists"}).waitFor()
      await shot("1-transcript")
      const shut = await tab.locator("#subagent-close").boundingBox()
      want(await tab.evaluate(([x, y]) => !!document.elementFromPoint(x, y)?.closest("#subagent-drawer"),
        [shut.x + shut.width / 2, shut.y + shut.height / 2]), "something lies over the transcript")
      await tab.locator("#subagent-close").click()
      await tab.locator("#subagent-drawer").waitFor({state: "detached"})
      await tab.locator(list + " #lineage-native").waitFor()

      await tab.evaluate(() => { window.same = true })
      await tab.locator("#lineage-running a").first().click()
      await tab.waitForFunction(() => document.querySelector("#thread-title, h1")?.innerText.includes("crane slots"))
      if (phone) {
        await tab.waitForTimeout(500)
        want(!await tab.locator("#thread-workbench[data-state=open]").count(), "the sheet covers the thread they went to")
      }
      await open(true)
      await tab.locator(list + " #lineage-parent a").waitFor()
      await tab.locator("#lineage-running [data-instance=annex]").waitFor()
      await tab.locator("#lineage-running", {hasText: "tides.csv"}).waitFor()
      const step = tab.locator("#lineage-running li a", {hasText: "Check the wind"})
      await step.locator("text=wind.report").waitFor()
      want(await tab.locator("#lineage-running li h5").count() === 3, "the flow does not show three stages")
      await shot("2-flow")
      const ends = await tab.locator("#lineage-running time").evaluateAll(all => all.map(el => Math.round(el.getBoundingClientRect().right)))
      want(ends.length > 2 && Math.max(...ends) - Math.min(...ends) <= 1, "the clocks end at " + ends.join(", ") + " px")
      const waits = tab.locator("#lineage-running a", {hasText: "Compare the rope offers"})
      want(/Opus 5\.5/.test(await waits.innerText()), "the waiting helper does not name its model")
      const flow = tab.locator("#lineage-running button[data-lineage^='flow:']")
      await flow.scrollIntoViewIfNeeded()
      const place = (await flow.boundingBox()).y
      const card = new URL(await tab.locator("#lineage-running li a", {hasText: "Open the full card"}).getAttribute("href"), chat).href
      await flow.click()
      await step.waitFor({state: "detached"})
      want((await flow.boundingBox()).y === place, "the flow moved as it folded")
      await tab.locator("#lineage-completed-toggle").click()
      await tab.locator("#lineage-completed > a").first().waitFor()
      want(await tab.locator("#lineage-completed > a").count() === 4, "not four completed")
      const done = tab.locator("#lineage-completed > a", {hasText: "Paint the crane rails"})
      want(/Opus 5\.5[^]*Merged/.test(await done.innerText()), "the finished worker does not say its model and Merged")
      for (const id of ["#lineage-parent a", "#lineage-running a >> nth=0"])
        want((await tab.locator(id).boundingBox()).height >= 44, id + " is too low for a finger")
      const stop = tab.locator("#lineage-running [data-lineage^='flow:'] + button[title=Cancel]")
      const box = await stop.boundingBox(), least = phone ? 44 : 24
      want(box.height >= least && box.width >= least, "Cancel is too small to press")
      want(!await tab.locator("#lineage-completed button, #lineage-running li button").count(), "Stop stands where nothing can be stopped")
      want(await tab.locator("#workbench-list").evaluate(el => el.scrollWidth <= el.clientWidth), "the list scrolls sideways")
      await shot("3-thread")
      if (width === 1440) {
        // In the narrowest card, beside a second one, a row grows before it cuts a name, a model or a tool.
        await tab.setViewportSize({width: 1324, height})
        await tab.waitForTimeout(600)
        if (!await tab.locator("#thread-workbench[data-state=open]").count()) await tab.locator("#workbench-toggle").click()
        await tab.locator("#workbench-cards").click()
        await tab.locator("#thread-inspector").waitFor()
        await tab.waitForTimeout(900)
        const narrow = await width_of("#thread-workbench")
        want(narrow >= 320 && narrow < 330, "the card of a pair is " + narrow + " px wide")
        const unfold = async () => {
          if (await tab.locator("#workbench-back").isVisible()) await tab.locator("#workbench-back").click()
          await tab.locator("#lineage-completed-toggle").waitFor()
          if (!await tab.locator("#lineage-completed > a").count()) await tab.locator("#lineage-completed-toggle").click()
          await tab.locator("#lineage-completed > a").first().waitFor()
        }
        await unfold()
        want(await tab.locator("#workbench-lineage [data-lineage]").filter({visible: true}).count() > 8, "the narrow card does not show the rows")
        const cut = await tab.locator("#workbench-lineage [data-lineage] span").evaluateAll(all => all.filter(el =>
          el.checkVisibility() && el.clientWidth > 0 && getComputedStyle(el).textOverflow === "ellipsis" && el.scrollWidth > el.clientWidth + 1).map(el => el.innerText.trim()))
        want(!cut.length, "the narrow card cuts " + cut.join(" / "))
        want(await tab.locator("#workbench-list").evaluate(el => el.scrollWidth <= el.clientWidth), "the narrow list scrolls sideways")
        await shot("5-pair")
        await tab.locator("#workbench-cards").click()
        await tab.locator("#thread-inspector").waitFor({state: "detached"})
        await tab.setViewportSize({width, height})
        await tab.waitForTimeout(600)
        await unfold()
      }

      const text = await width_of("#thread-col")
      await tab.waitForTimeout(6000)
      want(await width_of("#thread-col") === text, "a new look changed the text")
      want(await tab.locator("#lineage-completed > a").count() === 4, "a new look folded the list")

      await tab.locator("#lineage-parent a").click()
      await tab.waitForURL(url => url.pathname === "/chat/harbor-crew")
      if (!phone) await tab.locator("#lineage-native").waitFor()
      want(await tab.evaluate(() => window.same === true), "a tap loaded the page again")

      await tab.goto(card)
      const full = tab.locator("[data-flow-card]", {has: tab.locator("[aria-expanded=true]")})
      await full.waitFor()
      await tab.waitForTimeout(800)
      const {y} = await full.boundingBox()
      want(y >= 0 && y < height / 2, "the full card of the flow stands at " + Math.round(y) + " px")
      await shot("4-card")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
