// A swipe turns to the next tab of the panel beside a thread, by finger on the phone and by trackpad
// on the desk, and never over what moves sideways itself (ontic.web.threads.req.panel_swipe).
async (page, {act}) => {
  const misses = [], storageState = await page.context().storageState()
  await act("seed-artifacts-beside")
  const order = ["Workbench", "Artifacts", "Decisions", "Logs"]

  for (const [width, height] of [[390, 844], [1440, 900], [1966, 1000]]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, hasTouch: phone})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    let at = ""
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const el = (selector, opts) => tab.locator(selector, opts)
    // Chromium gets the touches of a real screen, and the others the events alone.
    const cdp = phone && await tab.context().newCDPSession(tab).catch(() => null)
    const finger = async (x, y, dx, dy) => {
      const steps = 8, point = n => ({x: x + dx * n / steps, y: y + dy * n / steps})
      if (cdp) {
        await cdp.send("Input.dispatchTouchEvent", {type: "touchStart", touchPoints: [point(0)]})
        for (let n = 1; n <= steps; n++) await cdp.send("Input.dispatchTouchEvent", {type: "touchMove", touchPoints: [point(n)]})
        await cdp.send("Input.dispatchTouchEvent", {type: "touchEnd", touchPoints: []})
      } else await tab.evaluate(points => {
        const on = document.elementFromPoint(points[0].x, points[0].y)
        points.forEach(({x, y}, n) => on.dispatchEvent(Object.assign(new Event(n ? "touchmove" : "touchstart", {bubbles: true}), {touches: [{clientX: x, clientY: y}]})))
        on.dispatchEvent(Object.assign(new Event("touchend", {bubbles: true}), {touches: []}))
      }, Array.from({length: steps + 1}, (_, n) => point(n)))
    }
    const pad = async (x, y, dx, dy, times = 6) => {
      await tab.waitForTimeout(400)
      await tab.mouse.move(x, y)
      // All at once, since a pause between two of them would begin another swipe.
      await Promise.all(Array.from({length: times}, () => tab.mouse.wheel(dx / 6, dy / 6)))
    }
    // In the middle of the panel, or on `what`.
    const swipe = async (dx, {dy = 0, what, from, times} = {}) => {
      // The tab of the swipe before can still be on its way, with its picture over the panel.
      const box = await tab.waitForFunction(what => {
        if (document.querySelector(".o-slide:not([hidden])")) return null
        const seen = [...document.querySelectorAll(what || "#thread-workbench:not([data-under]), .o-inspector")]
          .filter(el => !el.closest(".o-slide") && el.checkVisibility({visibilityProperty: true}))
        const r = seen.at(what ? 0 : -1)?.getBoundingClientRect()
        return r?.width ? {x: r.x, y: r.y, width: r.width, height: r.height} : null
      }, what)
      const b = await box.jsonValue()
      const x = from ?? b.x + b.width / 2, y = b.y + (what ? b.height / 2 : b.height * 0.7)
      phone ? await finger(x, y, dx, dy) : await pad(x, y, -dx, -dy, times)
      await tab.waitForTimeout(700)
    }
    const lit = () => tab.evaluate(() => {
      const row = [document.getElementById("panel-tabs"), ...document.querySelectorAll(".o-phone-tabs .o-panel-tabs")].find(el => el?.checkVisibility({visibilityProperty: true}) && !el.closest("[inert]"))
      return row?.querySelector("[aria-checked=true]")?.title.split(".")[0]
    })
    const far = phone ? 150 : 240
    try {
      for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
        at = where + "-" + width
        await tab.goto(new URL(path, page.url()).href)
        await el(".phx-connected #thread-top").waitFor()
        await tab.waitForTimeout(1200)
        if (phone) await el("#workbench-toggle").tap()
        await el("#thread-workbench[data-state=open]").waitFor()
        await tab.waitForTimeout(600)
        if (await el("#workbench-back").count()) { await el("#workbench-back").click(); await tab.waitForTimeout(500) }
        const address = tab.url()

        if (width === 1966) {
          // Two cards fit. The tabs that lead to the second one are passed over.
          await el("#panel-tabs-logs").click()
          await el("#thread-inspector, #evidence-drawer").first().waitFor()
          await tab.waitForTimeout(600)
          const bench = await el("#thread-workbench").boundingBox(), x = bench.x + bench.width / 2
          await pad(x, bench.y + bench.height * 0.7, far, 0)
          await tab.waitForTimeout(700)
          want(await lit() === "Decisions" && await el("#thread-inspector, #evidence-drawer").first().isVisible(), "beside Logs a swipe leads to " + await lit())
          continue
        }

        want(await lit() === "Workbench", "it starts on " + await lit())
        await swipe(far)
        want(await lit() === "Workbench", "a swipe past the start leads to " + await lit())
        await swipe(-30)
        want(await lit() === "Workbench", "a short swipe leads to " + await lit())
        await swipe(-60, {dy: -220})
        want(await lit() === "Workbench", "a scroll leads to " + await lit())
        if (phone) await swipe(-150, {dy: -130})
        want(await lit() === "Workbench", "a slanted scroll leads to " + await lit())
        for (const name of order.slice(1)) {
          // However far it goes, and however long a trackpad runs on, it is one tab.
          await swipe(phone ? -190 : -far, {times: 18})
          want(await lit() === name, "a swipe leads to " + await lit() + ", not " + name)
        }
        await swipe(-far)
        want(await lit() === "Logs", "a swipe past the end leads to " + await lit())
        await swipe(far)
        want(await lit() === "Decisions", "a swipe back leads to " + await lit())
        want(tab.url() === address, "it leads to " + tab.url())
        await swipe(far)
        want(await lit() === "Artifacts", "another one leads to " + await lit())
        if (phone) {
          await swipe(far, {from: 12})
          want(await lit() === "Artifacts", "a swipe from the edge leads to " + await lit())
        }
        if (!phone) {
          // Where a tab lies that way the browser never hears of the swipe, or it would go back too.
          const taken = (dx, dy) => tab.evaluate(async ([dx, dy]) => {
            await new Promise(done => setTimeout(done, 400))
            const on = [...document.querySelectorAll("#thread-workbench:not([data-under]), .o-inspector")].filter(el => el.checkVisibility()).at(-1).querySelector(".overflow-y-auto")
            return [1, 2, 3].map(() => !on.dispatchEvent(new WheelEvent("wheel", {deltaX: dx, deltaY: dy, bubbles: true, cancelable: true}))).join()
          }, [dx, dy])
          const all = "true,true,true", none = "false,false,false"
          want(await taken(-10, 2) === all, "the browser hears of a swipe to the tab before")
          want(await taken(10, 2) === all, "the browser hears of a swipe to the next tab")
          want(await taken(0, 40) === none && await taken(8, 40) === none, "the panel takes a scroll")
          await el("#panel-tabs-work").click()
          await el("#thread-workbench:not([data-under])").waitFor()
          await tab.waitForTimeout(500)
          want(await taken(-10, 2) === none, "the panel takes a swipe with no tab that way")
          want(await taken(10, 2) === all, "the browser hears of a swipe from the first tab")
          want(await lit() === "Workbench", "a few px lead to " + await lit())
          await el("#panel-tabs-artifacts").click()
          await el("#artifacts-rows > li").first().waitFor()
          await tab.waitForTimeout(500)
        }
        // What moves sideways itself keeps its touches.
        await el("#artifacts-list").evaluate(list => {
          const box = Object.assign(document.createElement("div"), {id: "wave68-wide", style: "overflow-x: auto; height: 120px; position: sticky; top: 0; background: canvas; z-index: 1"})
          box.innerHTML = '<div style="width: 2000px; height: 100px">wide</div>'
          list.prepend(box)
          list.scrollTo(0, 0)
        })
        await swipe(-far, {what: "#wave68-wide"})
        want(await lit() === "Artifacts", "a swipe over a wide table leads to " + await lit())
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw new Error(misses.join("; "))
}
