// In the thread a widget is a card of one height and never a frame. It opens in the workbench,
// and one that was opened keeps running: its frame loads once, whatever else is opened, while
// the Inspector comes and goes, while replies come in and after a dropped line. What is typed
// in it stays (ontic.web.threads.req.workbench_frames).
async (page, {act}) => {
  const misses = [], proof = await page.evaluate(() => window.__onticProofDir || ".")
  const storageState = await page.context().storageState(), origin = new URL(page.url()).origin
  const tabs = []
  // The pages stand open as the widgets come.
  for (const [width, height] of [[1728, 1080], [1440, 900], [1248, 800], [390, 844]]) {
    const phone = width === 390
    const context = await page.context().browser().newContext({viewport: {width, height}, storageState, isMobile: phone, hasTouch: phone})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    // One load of a frame is one request for its document, which nothing keeps.
    const loads = {}
    tab.on("request", r => { const at = new URL(r.url()).pathname; if (at.startsWith("/files/widgets/")) loads[at] = (loads[at] || 0) + 1 })
    await tab.goto(origin + "/chat/weather-station")
    await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
    tabs.push({width, phone, context, tab, loads})
  }
  await act("show-widgets")
  for (const {width, phone, context, tab, loads} of tabs) {
    const say = what => misses.push(width + " " + what)
    const open = "#thread-workbench[data-state=open]"
    const frame = async id => (await (await tab.locator('#workbench-frames [data-frame="part-' + id + '"] iframe').elementHandle()).contentFrame())
    const read = async id => (await frame(id)).evaluate(() => ({born, drawn, note: document.getElementById("note").value}))
    const shot = async name => { await tab.waitForTimeout(350); await tab.screenshot({path: proof + "/widgets-" + name + "-" + width + ".png"}) }
    const show = async id => {
      await tab.locator("#part-" + id + "-marker").scrollIntoViewIfNeeded()
      await tab.locator("#part-" + id + "-marker").click()
      await tab.waitForSelector(open + ' [data-frame="part-' + id + '"]:not([data-parked])')
      await tab.waitForTimeout(400)
    }
    // Beside the text it stays open, and its list takes the widget's place.
    const close = async () => {
      if (width >= 1440) await tab.locator("#workbench-back").click()
      else {
        await tab.locator("#workbench-close").click()
        await tab.waitForSelector("#thread-workbench[data-state=closed]", {state: "attached"})
      }
      await tab.waitForTimeout(300)
    }
    try {
      const cards = tab.locator("#entries section[data-marker^=part-station]")
      await cards.nth(5).waitFor()
      if (await cards.count() !== 6) say("shows " + await cards.count() + " cards")
      const tall = await cards.evaluateAll(all => all.map(el => el.offsetHeight))
      if (tall.some(h => h !== 60)) say("cards are " + tall + " px high")
      if (await tab.locator("#entries iframe").count()) say("a frame in the thread")
      if (Object.keys(loads).length) say("a widget loaded before it was opened")
      await cards.nth(1).scrollIntoViewIfNeeded()
      await shot("cards")

      await show("station-1")
      await (await frame("station-1")).locator("#note").fill("north wall")
      const first = await read("station-1")
      const same = async what => {
        const now = await read("station-1").catch(error => ({gone: error.message.slice(0, 80)}))
        if (now.born !== first.born) say(what + ": the widget began again")
        if (now.note !== "north wall") say(what + ": the note reads " + JSON.stringify(now))
      }
      const room = await tab.evaluate(() => {
        const at = id => { const r = document.querySelector(id).getBoundingClientRect(); return [r.left, r.top, r.width, r.height].map(Math.round) }
        return [at("#workbench-room"), at("#workbench-frames"), at("#workbench-frames iframe")].map(String)
      })
      const off = room.map(at => at.split(",").map((n, i) => Math.abs(n - room[0].split(",")[i]))).flat()
      if (Math.max(...off) > 1) say("the frame is not on its place: " + room.join(" and "))
      await shot("open")

      // From one to the next in the list. The typed one stays past the limit.
      for (const id of ["station-2", "station-3", "station-4", "station-5"]) {
        await tab.locator("#workbench-back").click()
        if (id === "station-2") await shot("list")
        await tab.locator("#workbench-row-part-" + id).click()
        await tab.waitForSelector(open + ' [data-frame="part-' + id + '"]:not([data-parked])')
        await tab.waitForTimeout(200)
        await same("after " + id)
      }
      const alive = await tab.locator("#workbench-frames iframe").count()
      if (alive !== (phone ? 2 : 4)) say(alive + " frames alive")
      const parked = await read("station-1")
      await tab.waitForTimeout(1000)
      const drew = (await read("station-1")).drawn - parked.drawn
      if (drew > 2) say("a parked widget drew " + drew + " times in 1 s")

      await tab.locator("#workbench-back").click()
      await tab.locator("[id^='workbench-row-files-code']").click()
      await tab.locator("#workbench-file code").waitFor()
      if (await tab.locator("#workbench-file .l:visible").count() !== 40) say("the file is not whole")
      if (await tab.locator("#workbench-file .l").evaluateAll(all => new Set(all.map(l => l.getBoundingClientRect().top)).size) !== 40) say("the file's lines do not stand under each other")
      await tab.locator("#workbench-file [class*=hljs]").first().waitFor()
      await shot("file")
      await same("after a file")

      await tab.locator("#workbench-back").click()
      await tab.locator("#workbench-row-part-station-1").click()
      await tab.waitForTimeout(300)
      await same("opened again from the list")
      if (!phone) {
        await tab.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
        // In a wide window it stands beside the Inspector, else it waits under it.
        await tab.waitForSelector(width === 1728 ? "#thread[data-inspector-open]" : open + "[data-under]", {state: "attached"})
        await tab.waitForTimeout(400)
        await same(width === 1728 ? "beside the Inspector" : "under the Inspector")
        await tab.keyboard.press("Escape")
        await tab.waitForSelector(open + ':not([data-under]) [data-frame="part-station-1"]:not([data-parked])')
        await tab.waitForTimeout(400)
        await same("back from the Inspector")
      }
      await act("live-reply")
      await tab.waitForTimeout(400)
      await same("after a reply")
      // Full screen is the same panel, so the frame grows with its place and loads no second time.
      for (const [name, large] of [["in full screen", true], ["back beside the thread", false]]) {
        await tab.locator("#workbench-full").click()
        await tab.waitForSelector("#thread-workbench" + (large ? "[data-fullscreen=true]" : ":not([data-fullscreen])"))
        await tab.waitForTimeout(500)
        await same(name)
        const [place, at] = await tab.evaluate(() => ["#workbench-room", '#workbench-frames [data-frame="part-station-1"] iframe'].map(id => {
          const r = document.querySelector(id).getBoundingClientRect()
          return [r.left, r.top, r.width, r.height].map(Math.round)
        }))
        if (place.some((n, i) => Math.abs(n - at[i]) > 1)) say(name + " the frame is at " + at + ", its place at " + place)
        if (large) await shot("full")
      }

      await tab.evaluate(() => new Promise(done => { liveSocket.disconnect(() => { liveSocket.connect(); done() }) }))
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await tab.waitForSelector(open + ' [data-frame="part-station-1"]:not([data-parked])').catch(() => say("the dropped line closed the workbench"))
      await tab.waitForTimeout(800)
      await same("after the line dropped")
      await shot("line-back")
      await tab.locator("#workbench-widget-theme-dark").click()
      await tab.locator("#workbench-widget-theme-light").click()
      // A pick in the widget opens the field for their comment, which goes to the message.
      await tab.locator("#workbench-widget-comment").click()
      if (!await tab.locator("#workbench-widget-hint").isVisible()) say("no hint while they pick")
      await (await frame("station-1")).locator("h1").click()
      await tab.locator("#workbench-widget-pick-comment").fill("Larger, please.")
      await shot("comment")
      if (!phone && !await tab.evaluate(() => {
        const at = document.getElementById("workbench-widget-pick").getBoundingClientRect(), panel = document.getElementById("thread-workbench").getBoundingClientRect()
        return at.left >= panel.left && at.right <= panel.right
      })) say("the panel cuts the field for a comment")
      await tab.locator("#workbench-widget-pick button[type=submit]").click()
      await tab.locator("#composer-chips [data-chip=element]").waitFor({state: "attached"})
      if (await tab.locator("#workbench-widget-hint").isVisible()) say("the hint stayed")
      await tab.locator("#workbench-widget-snap").click()
      await tab.locator("#annotator").waitFor()
      await tab.keyboard.press("Escape")
      await tab.locator("#annotator").waitFor({state: "detached"})
      await same("after a comment and a snap")
      await close()
      await same("closed")
      await show("station-1")
      await same("opened again")
      await close()
      const all = Object.values(loads)
      console.log("  ", width, "loads", JSON.stringify(all))
      if (all.length !== 5 || all.some(n => n !== 1)) say("frames loaded " + all.join(", ") + " times")
      const over = await tab.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth)
      if (over > 0) say("reaches " + over + " px past the right")
    } catch (error) {
      say(error.message.slice(0, 400))
      await tab.screenshot({path: proof + "/widgets-failed-" + width + ".png"})
    }
    await context.close()
  }
  // The same on a linked machine's thread, where a widget is read when it is opened.
  for (const width of [1440, 390]) {
    const phone = width === 390, say = what => misses.push("linked " + width + " " + what)
    const context = await page.context().browser().newContext({viewport: {width, height: 900}, storageState, isMobile: phone, hasTouch: phone})
    const tab = await context.newPage(), loads = {}
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => say("page error: " + error.message.slice(0, 200)))
    tab.on("request", r => { const at = new URL(r.url()).pathname; if (at.startsWith("/files/widgets/")) loads[at] = (loads[at] || 0) + 1 })
    const shown = id => tab.locator('#thread-workbench[data-state=open] [data-frame="part-' + id + '"]:not([data-parked]) iframe')
    const read = async id => (await (await shown(id).elementHandle()).contentFrame()).evaluate(() => ({born, note: document.getElementById("note").value}))
    try {
      await tab.goto(origin + "/instances/sparebox/chat/weather-far")
      await tab.locator("#entries section[data-marker^=part-station]").nth(5).waitFor()
      if (await tab.locator("#entries iframe").count()) say("a frame in the thread")
      await tab.locator("#part-station-1-marker").click()
      await shown("station-1").waitFor()
      await shown("station-1").contentFrame().locator("#note").fill("south wall")
      const first = await read("station-1")
      const same = async what => {
        const now = await read("station-1")
        if (now.born !== first.born || now.note !== "south wall") say(what + ": it reads " + JSON.stringify(now))
      }
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/widgets-linked-" + width + ".png"})
      await tab.locator("#workbench-back").click()
      await tab.locator("#workbench-row-part-station-2").click()
      await shown("station-2").waitFor()
      await tab.locator("#workbench-back").click()
      await tab.locator("#workbench-row-part-station-1").click()
      await same("after another")
      await tab.evaluate(() => new Promise(done => { liveSocket.disconnect(() => { liveSocket.connect(); done() }) }))
      await tab.waitForTimeout(1500)
      await shown("station-1").waitFor()
      await same("after the line dropped")
      console.log("  ", "linked", width, "loads", JSON.stringify(Object.values(loads)))
      if (Object.values(loads).join() !== "1,1") say("frames loaded " + Object.values(loads))
    } catch (error) {
      say(error.message.slice(0, 400))
      await tab.screenshot({path: proof + "/widgets-linked-failed-" + width + ".png"})
    }
    await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
