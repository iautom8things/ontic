// Where the workbench stands: on a track the thread keeps from its first paint, over a thread with no
// room for one, beside the Inspector or under it, and as a sheet on the phone
// (ontic.web.threads.req.workbench_place).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-workbench-place")
  const chat = new URL("/chat/sail-loft", page.url()).href
  const open = "#thread-workbench[data-state=open]"
  const box = (tab, what) => tab.locator(what).evaluate(el => {
    const {left, top, right, bottom, width, height} = el.getBoundingClientRect()
    return {left, top, right, bottom, width, height}
  })
  const visible = (tab, what) => tab.locator(what).evaluateAll(all => all.some(el => getComputedStyle(el).visibility === "visible" && el.getClientRects().length > 0))
  // The first reply in view: its width and its height in the window.
  const text = tab => tab.evaluate(() => {
    const now = window.watched ||= [...document.querySelectorAll("#entries article")].find(el => el.getBoundingClientRect().bottom > 120)
    const {top, width} = now.getBoundingClientRect()
    return {top, width}
  })
  const start = async options => {
    const tab = await page.context().browser().newPage({storageState, ...options})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    await tab.goto(chat)
    await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
    // What the agent says comes while the page is open.
    for (let n = 0; n < 8; n++) await act("live-reply")
    await tab.locator("#entries article").first().waitFor({state: "attached"})
    await tab.waitForTimeout(700)
    return tab
  }
  const up = async tab => {
    await tab.mouse.move(700, 400)
    await tab.mouse.wheel(0, -500)
    await tab.waitForTimeout(500)
  }

  // A thread with nothing for it has its workbench open on the info of the thread, and the first
  // item moves nothing. It takes no keys, and no key and no button closes it.
  {
    const want = (ok, what) => { if (!ok) misses.push("first item: " + what) }
    const tab = await start({viewport: {width: 1440, height: 900}})
    const room = () => tab.locator("#thread").evaluate(el => parseFloat(getComputedStyle(el).marginInlineEnd))
    await tab.locator(open + " #workbench-list #thread-meters").waitFor()
    want(await room() === 444, "its track is " + await room())
    want(!await tab.locator("#workbench-close").count(), "it has a Close")
    want(!await tab.evaluate(() => document.getElementById("thread-workbench").contains(document.activeElement)), "it took the keys")
    await tab.screenshot({path: proof + "/place-0-info.png"})
    await up(tab)
    const before = await text(tab)
    await act("ask-workbench")
    await tab.locator("#workbench-rows [data-item]").first().waitFor()
    await tab.waitForTimeout(500)
    const after = await text(tab)
    want(after.width === before.width && Math.abs(after.top - before.top) <= 1, "it moved the text " + JSON.stringify([before, after]))
    await tab.locator("#thread-workbench").focus()
    await tab.keyboard.press("Escape")
    await tab.locator("#workbench-toggle:visible, #panel-tabs-work").first().click()
    await tab.waitForTimeout(400)
    want(await visible(tab, open), "it closed")
    // A window made narrower closes it, and a wider one opens it.
    await tab.setViewportSize({width: 1200, height: 900})
    await tab.waitForSelector("#thread-workbench[data-state=closed]", {state: "attached"})
    await tab.setViewportSize({width: 1440, height: 900})
    await tab.locator(open).waitFor()
    await tab.close()
  }

  const views = [[1728, 1080], [1440, 900], [1248, 800], [390, 844]]
  for (const colorScheme of ["dark", "light"]) for (const [width, height] of views) {
    const phone = width === 390, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await start({viewport: {width, height}, colorScheme, hasTouch: phone})
    const near = (a, b) => Math.abs(a - b) <= 1
    const shot = async name => {
      await tab.waitForTimeout(350)
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/place-" + name + "-" + at + ".png"})
    }
    const fits = async what => want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth && document.getElementById("main").scrollWidth <= document.getElementById("main").clientWidth), what + " scrolls sideways")
    try {
      if (phone) {
        const toggle = tab.locator("#workbench-toggle")
        await toggle.tap()
        await tab.locator(open).waitFor()
        await tab.waitForTimeout(500)
        want((await box(tab, "#thread-state")).height <= 20, "the presence word takes two lines")
        want(near((await box(tab, open)).height / height * 100, 64), "the list is " + (await box(tab, open)).height + " px")
        await shot("1-list")
        await tab.locator("#workbench-rows button").first().tap()
        await tab.waitForTimeout(500)
        want(near((await box(tab, open)).height / height * 100, 92), "an item is " + (await box(tab, open)).height + " px")
        for (const id of ["#workbench-back", "#workbench-close", "#workbench-after"])
          want((await box(tab, id)).height >= 44, id + " is " + (await box(tab, id)).height + " px high")
        await fits("the sheet")
        await shot("2-item")
        await tab.goBack()
        await tab.locator("#workbench-list").waitFor()
        await tab.waitForTimeout(500)
        want(near((await box(tab, open)).height / height * 100, 64), "back at the list it is " + (await box(tab, open)).height + " px")
        await tab.goBack()
        await tab.waitForSelector("#thread-workbench[data-state=closed]", {state: "attached"})
        want(tab.url() === chat, "Back left the thread")
        continue
      }
      await up(tab)
      const before = await text(tab)
      await shot("1-thread")
      await tab.locator("#workbench-toggle:visible, #panel-tabs-work").first().click()
      await tab.locator(open).waitFor()
      // A busy machine starts the slide late, so what counts is where it comes to rest.
      await tab.waitForFunction(what => Math.abs(innerWidth - 12 - document.querySelector(what).getBoundingClientRect().right) < 1, open).catch(() => {})
      await tab.waitForTimeout(500)
      const opened = await text(tab), bench = await box(tab, open)
      want(opened.width === before.width && near(opened.top, before.top), "opening moved the text " + JSON.stringify([before, opened]))
      want(bench.right === width - 12, "right gap " + (width - bench.right))
      if (width === 1248) {
        const top = await box(tab, "#thread-top"), dock = await box(tab, "#composer-dock")
        want(near(bench.top, top.bottom + 12) && near(bench.bottom, dock.top - 12), "it covers the header or the composer")
      } else {
        want(bench.top === 12 && bench.bottom === height - 12, "top and bottom gaps " + bench.top + " " + (height - bench.bottom))
        want(near(bench.left - (await box(tab, "#thread")).right, 12), "left gap " + (bench.left - (await box(tab, "#thread")).right))
        want(bench.width === 420, "it is " + bench.width + " px wide")
      }
      await tab.locator("#workbench-rows button").first().click()
      const field = tab.locator(".o-workbench-item:not([hidden]) textarea")
      await field.fill("As on the old map.")
      await shot("2-open")
      await fits("the open workbench")

      const row = await box(tab, "#panel-tabs-work"), was = await box(tab, open)
      await tab.locator("#panel-tabs-logs").click()
      const side = ".o-sheet.o-inspector[data-state=open]"
      await tab.locator(side).waitFor()
      await tab.waitForTimeout(700)
      const inspector = await box(tab, side), beside = await text(tab)
      await shot("3-inspector")
      await fits("the Inspector")
      if (width === 1728) {
        const both = await box(tab, open)
        want(await visible(tab, open) && both.right === inspector.left - 12 && both.width === 360, "side by side " + JSON.stringify([both, inspector]))
        want(!await tab.locator("#panel-tabs-logs").count(), "the workbench offers Logs beside Logs")
        want(await visible(tab, "#inspector-title"), "Logs beside the workbench has no name")
        want(beside.width >= 540, "the text has " + beside.width + " px")
        want(near(beside.top, opened.top), "the text moved by " + (beside.top - opened.top))
        await tab.locator("#inspector-close, #evidence-close").first().click()
      } else {
        want(!await visible(tab, open) && await tab.locator(open + "[inert]").count() === 1, "the workbench is not away")
        if (width === 1440) {
          want(beside.width === opened.width && near(beside.top, opened.top), "the Inspector moved the text " + JSON.stringify([opened, beside]))
        }
        // One card: Logs has the workbench's place, and the tabs over it stand still.
        want(["left", "top", "right", "bottom"].every(edge => near(inspector[edge], was[edge])), "Logs stands elsewhere " + JSON.stringify([was, inspector]))
        const now = await box(tab, "#panel-tabs-work"), close = await box(tab, "#inspector-close, #evidence-close")
        want(near(now.left, row.left) && near(now.top, row.top), "the tabs moved " + JSON.stringify([row, now]))
        want(now.top >= inspector.top && close.bottom <= inspector.top + 49 && close.right <= inspector.right, "Close is not in the tab row")
        want(await tab.locator("#panel-tabs-logs[aria-checked=true]").count() === 1, "Logs is not lit")
        const back = tab.locator("#panel-tabs-work")
        want(/^Workbench\s*\d+\s*waiting$/.test((await back.innerText()).trim()), "the tab reads " + await back.innerText())
        await back.click()
      }
      await tab.waitForSelector(side, {state: "detached"})
      await tab.waitForTimeout(500)
      want(await visible(tab, open), "the workbench did not come back")
      want(await field.inputValue() === "As on the old map.", "words lost under the Inspector")
      const again = await text(tab)
      want(again.width === opened.width && near(again.top, opened.top), "back the text stands elsewhere " + JSON.stringify([opened, again]))

      // Escape closes the Inspector first, and never both.
      await tab.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
      await tab.locator(side).waitFor()
      await tab.waitForTimeout(400)
      await tab.keyboard.press("Escape")
      await tab.waitForSelector(side, {state: "detached"})
      await tab.waitForTimeout(500)
      want(await tab.locator(open).count() === 1, "Escape closed both")
      await field.fill("")

      // Their width is there from the first paint of the next page.
      const grip = await box(tab, "#workbench-grip")
      await tab.mouse.move(grip.left + 2, grip.top + 300)
      await tab.mouse.down()
      await tab.mouse.move(grip.left + 42, grip.top + 300, {steps: 4})
      await tab.mouse.up()
      const narrow = (await box(tab, open)).width
      want(near(narrow, bench.width - 40), "dragged to " + narrow)
      await tab.addInitScript(() => {
        window.margins = []
        const look = () => {
          const thread = document.getElementById("thread")
          if (thread) window.margins.push(getComputedStyle(thread).marginInlineEnd)
          if (window.margins.length < 60) requestAnimationFrame(look)
        }
        requestAnimationFrame(look)
      })
      await tab.goto(chat + "?workbench=all")
      await tab.locator(open + " #workbench-list").waitFor()
      await tab.waitForTimeout(1200)
      want(near((await box(tab, open)).width, narrow), "after a reload it is " + (await box(tab, open)).width)
      const margins = [...new Set(await tab.evaluate(() => window.margins))]
      want(margins.length === 1 && margins[0] === (width === 1248 ? "0px" : narrow + 24 + "px"), "margins while it loaded " + margins)
    } catch (error) {
      misses.push(at + ": " + error.message.slice(0, 300))
      await shot("failed")
    } finally {
      await tab.close()
    }
  }

  // A linked thread stands the same.
  {
    const want = (ok, what) => { if (!ok) misses.push("linked: " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width: 1440, height: 900}})
    tab.setDefaultTimeout(10000)
    try {
      await tab.goto(new URL("/instances/sparebox/chat/triage-pm", page.url()).href)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await tab.waitForTimeout(700)
      const room = () => tab.locator("#thread").evaluate(el => parseFloat(getComputedStyle(el).marginInlineEnd))
      want(await room() === 444, "its track is " + await room())
      await tab.locator(open).waitFor()
      want((await box(tab, open)).width === 420 && await room() === 444, "it is not open beside the text")
      // That machine sends no activity and no logins here, so this asks for Usage itself.
      await tab.evaluate(() => liveSocket.execJS(document.getElementById("thread"), JSON.stringify([["push", {event: "inspect_tab", value: {tab: "usage", profile: "work"}}]])))
      await tab.locator(".o-panel-bar[data-covers]").waitFor()
      want(await room() === 444 && !await visible(tab, open), "the Inspector is not in its place")
      await tab.screenshot({path: proof + "/place-4-linked.png"})
      await tab.locator("#panel-tabs-work").click()
      await tab.waitForSelector(".o-panel-bar[data-covers]", {state: "detached"})
      await tab.waitForTimeout(400)
      want(await visible(tab, open) && !new URL(tab.url()).search, "the tab left " + tab.url())
    } catch (error) {
      misses.push("linked: " + error.message.slice(0, 300))
    } finally {
      await tab.close()
    }
  }
  // Beside the text it is there from the first paint, at its place, also before the page is
  // connected, and nothing slides or moves after it. Else none of it shows.
  for (const path of ["/chat/sail-loft", "/instances/sparebox/chat/triage-pm"])
    for (const width of [1966, 1728, 1440, 1248, 390]) for (const side of width > 760 ? [null, 480] : [null]) for (const linked of [true, false]) {
      const at = path.split("/").pop() + " " + width + (side ? " with a wide sidebar" : "") + (linked ? "" : " with no socket"), want = (ok, what) => { if (!ok) misses.push(at + ": " + what) }
      const tab = await page.context().browser().newPage({storageState, viewport: {width, height: 900}, hasTouch: width === 390})
      tab.setDefaultTimeout(10000)
      try {
        // A socket that never answers leaves the page as the server drew it.
        if (!linked) await tab.routeWebSocket(/\/live\/websocket/, () => {})
        if (side) await tab.addInitScript(side => localStorage.setItem("ontic:rail-width", side), side)
        await tab.addInitScript(() => {
          window.places = []
          const look = () => {
            const sheet = document.getElementById("thread-workbench"), thread = document.getElementById("thread-body")
            if (sheet && thread && document.readyState !== "loading") {
              const {left, right, width} = sheet.getBoundingClientRect(), style = getComputedStyle(sheet), text = thread.getBoundingClientRect()
              const shows = style.visibility === "visible" && width > 0 && left < innerWidth
              const now = JSON.stringify({bench: shows ? [left, right].map(Math.round) : null, text: [text.left, text.right].map(Math.round)})
              if (window.places.at(-1) !== now) window.places.push(now)
            }
            requestAnimationFrame(look)
          }
          requestAnimationFrame(look)
        })
        await tab.goto(new URL(path, page.url()).href)
        await tab.waitForSelector((linked ? ".phx-connected " : "") + "#thread-workbench", {state: "attached"})
        await tab.waitForTimeout(1500)
        const places = await tab.evaluate(() => window.places), room = await tab.evaluate(() => parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--o-wb-left")) >= 359)
        want(places.length === 1, "it moved " + places.join(" then "))
        const last = JSON.parse(places.at(-1))
        want(room ? last.bench?.[1] === width - 12 : !last.bench, "it stands at " + places.at(-1))
        want(!await tab.evaluate(() => document.getElementById("thread-workbench").contains(document.activeElement)), "it has the keys")
        if (width === 1440 && !side) await tab.screenshot({path: proof + "/place-6-first-" + at.replaceAll(" ", "-") + ".png"})
      } catch (error) {
        misses.push(at + ": " + error.message.slice(0, 300))
      } finally {
        await tab.close()
      }
    }

  // On the track, open or not, the marks of the turns stand left of the text wherever its least
  // width leaves them room.
  {
    await act("ask-workbench")
    // Widgets make the thread long enough to scroll.
    await act("show-widgets")
    const least = 540 + 68 + 24
    for (const path of ["/chat/sail-loft", "/instances/sparebox/chat/triage-pm"])
      for (const width of [1966, 1728, 1440]) for (const side of [null, 480]) {
        const at = path.split("/").pop() + " " + width + (side ? " with a wide sidebar" : ""), want = (ok, what) => { if (!ok) misses.push(at + ": " + what) }
        const tab = await page.context().browser().newPage({storageState, viewport: {width, height: 1000}})
        tab.setDefaultTimeout(10000)
        try {
          if (side) await tab.addInitScript(side => localStorage.setItem("ontic:rail-width", side), side)
          await tab.goto(new URL(path, page.url()).href)
          await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
          await tab.waitForTimeout(900)
          const look = () => tab.evaluate(() => {
            const main = document.getElementById("main").getBoundingClientRect(), space = document.getElementById("thread-body"), style = getComputedStyle(space), box = space.getBoundingClientRect()
            const left = box.left + parseFloat(style.paddingLeft), right = box.right - parseFloat(style.paddingRight)
            return {track: parseFloat(getComputedStyle(document.getElementById("thread")).marginInlineEnd), main: main.width, left: left - main.left, text: right - left, marks: !document.querySelector("#thread-rail [data-rail]").hidden}
          })
          const shut = await look()
          want(!!shut.track === (await tab.locator(open).count() === 1), "with a track of " + shut.track + " px it is " + (await tab.locator(open).count() ? "open" : "closed"))
          if (shut.track) {
            const room = shut.main - shut.track, fits = room >= least
            want((shut.left >= 68) === fits, "the margin " + JSON.stringify(shut))
            // The linked one has too few turns for marks.
            if (path === "/chat/sail-loft") want(shut.marks === fits, "the marks " + JSON.stringify(shut))
            want(shut.text >= Math.min(540, room - 48), "the text has " + shut.text + " px")
          }
          await tab.screenshot({path: proof + "/place-5-marks-" + at.replaceAll(" ", "-") + ".png"})
        } catch (error) {
          misses.push(at + ": " + error.message.slice(0, 300))
        } finally {
          await tab.close()
        }
      }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
