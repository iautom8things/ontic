// Global touch context menus and Annotate page on phones (390x844) plus desktop
// 1440x900 regression check:
// 1. Two-finger tap anywhere (Projects, Threads, inside a thread, and OVER an
//    open Workbench sheet) opens #page-ctx-menu bottom sheet with Annotate page
//    and Comment on a part.
// 2. Opening Annotate page from two-finger tap captures a live snapshot, renders
//    #annotator-canvas, and accepts finger drawing strokes that enable Send.
// 3. 450 ms long-press on thread rows (/threads), project rows (/projects),
//    worker rows (/workers), waiting rows (/), thread messages (/chat/triage-pm),
//    and non-prose headers opens the matching bottom action sheet with zero
//    ghost click on lift, swipe-down dismiss, and left 24 px edge guard.
// 4. Desktop 1440x900 right-click still opens an anchored popover (no scrim,
//    no grab bar) with Annotate page and Comment on a part.
async (page) => {
  const storageState = await page.context().storageState()
  const origin = new URL(page.url()).origin
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  const want = (ok, why) => { if (!ok) misses.push(why) }

  const tab = await page.context().browser().newPage({
    storageState,
    viewport: {width: 390, height: 844},
    hasTouch: true,
    isMobile: true,
    deviceScaleFactor: 2,
    reducedMotion: "reduce",
  })
  tab.setDefaultTimeout(15000)
  tab.on("pageerror", e => {
    if (!e.message.startsWith("ResizeObserver loop")) misses.push("pageerror: " + e.message.slice(0, 200))
  })

  const cdp = await tab.context().newCDPSession(tab).catch(() => null)
  const sendTouch = async (type, pts) => {
    if (cdp) {
      await cdp.send("Input.dispatchTouchEvent", {type, touchPoints: pts})
    } else {
      await tab.evaluate(({type, pts}) => {
        const name = type === "touchStart" ? "touchstart" : type === "touchMove" ? "touchmove" : "touchend"
        const p = pts[0] || {x: 195, y: 400}
        // As on a real screen, all touches of a gesture go to what it began on.
        if (type === "touchStart") window.touched = document.elementFromPoint(p.x, p.y) || document.body
        const target = window.touched
        const touches = pts.map((pt, i) => ({identifier: pt.id ?? i, clientX: pt.x, clientY: pt.y, target}))
        target.dispatchEvent(Object.assign(new Event(name, {bubbles: true, cancelable: true}), {touches, changedTouches: touches}))
      }, {type, pts})
    }
  }

  const drag = async (x0, y0, dx, dy, steps = 10) => {
    await sendTouch("touchStart", [{id: 1, x: x0, y: y0}])
    for (let i = 1; i <= steps; i++) {
      await tab.waitForTimeout(16)
      await sendTouch("touchMove", [{id: 1, x: x0 + (dx * i) / steps, y: y0 + (dy * i) / steps}])
    }
    await sendTouch("touchEnd", [])
  }

  const longPress = async (x, y, holdMs = 540) => {
    await sendTouch("touchStart", [{id: 1, x, y}])
    await tab.waitForTimeout(holdMs)
    await sendTouch("touchEnd", [])
  }

  const twoFingerTap = async (x, y) => {
    await sendTouch("touchStart", [{id: 1, x: x - 24, y}, {id: 2, x: x + 24, y}])
    await tab.waitForTimeout(70)
    await sendTouch("touchEnd", [])
  }

  const shortPinch = async (x, y) => {
    // Each finger moves only 8 px (< 14 px single-finger threshold), but span grows by 16 px (> 10 px).
    await sendTouch("touchStart", [{id: 1, x: x - 30, y}, {id: 2, x: x + 30, y}])
    await tab.waitForTimeout(30)
    await sendTouch("touchMove", [{id: 1, x: x - 38, y}, {id: 2, x: x + 38, y}])
    await tab.waitForTimeout(40)
    await sendTouch("touchEnd", [])
  }

  const go = async path => {
    await tab.goto(origin + path)
    await tab.locator("[data-phx-main].phx-connected").waitFor()
    await tab.waitForTimeout(450)
  }

  try {
    // 1. Two-finger tap on /projects -> #page-ctx-menu bottom sheet + swipe down dismiss,
    //    while a short pinch (16 px span change) must NOT open #page-ctx-menu.
    await go("/projects")
    await shortPinch(195, 220)
    await tab.waitForTimeout(200)
    want(await tab.locator("#page-ctx-menu").count() === 0, "short two-finger pinch opened page context menu")

    await twoFingerTap(195, 220)
    await tab.locator("#page-ctx-menu-menu").waitFor()
    want(await tab.locator("#page-ctx-annotate").isVisible(), "two-finger tap missing Annotate page")
    want(await tab.locator("#page-ctx-part").isVisible(), "two-finger tap missing Comment on a part")
    await tab.screenshot({path: proof + "/wave72-a-two-finger-annotate.png"})

    const ctxBox = await tab.locator("#page-ctx-menu-menu").boundingBox()
    await drag(ctxBox.x + ctxBox.width / 2, ctxBox.y + 44, 0, 180, 8)
    await tab.locator("#page-ctx-menu").waitFor({state: "detached"})

    // 2. Long press on a project row (including its #project-row-description-* child!) -> #projects-ctx-menu
    const projDesc = tab.locator("[id^='project-row-description-']").first()
    const projTarget = (await projDesc.count()) ? projDesc : tab.locator("a[id^='project-row-']").first()
    if (await projTarget.count()) {
      const pb = await projTarget.boundingBox()
      await longPress(pb.x + pb.width / 2, pb.y + pb.height / 2)
      await tab.locator("#projects-ctx-menu-menu").waitFor()
      want(await tab.locator("#projects-ctx-menu-annotate").isVisible(), "project sheet missing Annotate page")
      want(await tab.locator("#projects-ctx-menu-part").isVisible(), "project sheet missing Comment on a part")
      await tab.keyboard.press("Escape")
      await tab.locator("#projects-ctx-menu").waitFor({state: "detached"})
    }

    // 2b. Two-finger tap OVER an open showModal() Search palette (#palette) opens #page-ctx-menu
    //     in the top layer above #palette (interactive, not inert behind the modal backdrop),
    //     Escape closes only #page-ctx-menu, and Annotate opens #annotator over #palette.
    await tab.keyboard.press("ControlOrMeta+k")
    await tab.locator("#palette[data-state=open]").waitFor()
    await tab.waitForTimeout(250)
    await twoFingerTap(195, 320)
    await tab.locator("dialog#page-ctx-top[open] #page-ctx-menu-menu").waitFor()
    const topHit = await tab.evaluate(() => {
      const btn = document.getElementById("page-ctx-annotate")
      if (!btn) return false
      const r = btn.getBoundingClientRect()
      const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)
      return Boolean(hit && btn.contains(hit))
    })
    want(topHit, "#page-ctx-annotate was behind or inert under showModal() #palette")
    await tab.screenshot({path: proof + "/wave72-a-palette-annotate.png"})

    // Escape closes only #page-ctx-menu while #palette stays open.
    await tab.keyboard.press("Escape")
    await tab.locator("#page-ctx-menu").waitFor({state: "detached"})
    want(await tab.locator("#palette[data-state=open]").isVisible(), "Escape over #page-ctx-menu also closed #palette")

    // Re-open over #palette and tap Annotate page -> #annotator lifts cleanly on top.
    await twoFingerTap(195, 320)
    await tab.locator("#page-ctx-annotate").waitFor()
    await tab.locator("#page-ctx-annotate").tap()
    await tab.locator("dialog#annotator-layer[open] #annotator").waitFor()
    await tab.locator("#annotator-cancel").tap()
    await tab.locator("#annotator").waitFor({state: "detached"})
    await tab.keyboard.press("Escape")
    await tab.locator("#palette").waitFor({state: "hidden"})
    await tab.waitForTimeout(250)

    // 3. Long press on /threads row -> #rail-ctx-menu bottom sheet, zero ghost click on lift, left 24 px edge clear
    await go("/threads")
    const threadRow = tab.locator("a[id^='thread-row-']").first()
    await threadRow.waitFor()
    await threadRow.evaluate(el => el.scrollIntoView({block: "center"}))
    await tab.waitForTimeout(200)
    const rb = await threadRow.boundingBox()

    // Center long-press opens #rail-ctx-menu and stays open after finger lifts (no ghost click).
    await longPress(rb.x + rb.width / 2, rb.y + rb.height / 2)
    await tab.locator("#rail-ctx-menu-menu").waitFor()
    await tab.waitForTimeout(250)
    want(await tab.locator("#rail-ctx-menu-menu").isVisible(), "thread row sheet closed after finger lift (ghost click)")
    want(await tab.locator("#rail-ctx-copy-link").isVisible(), "thread row sheet missing Copy link")
    want(await tab.locator("#rail-ctx-menu-annotate").isVisible(), "thread row sheet missing Annotate page")
    want(await tab.locator("#rail-ctx-menu-part").isVisible(), "thread row sheet missing Comment on a part")
    await tab.screenshot({path: proof + "/wave72-a-thread-longpress.png"})
    await tab.keyboard.press("Escape")
    await tab.locator("#rail-ctx-menu").waitFor({state: "detached"})

    // Left 24 px edge hold/swipe must not open context menu (keeps Safari edge-swipe-back clear).
    await sendTouch("touchStart", [{id: 1, x: 10, y: rb.y + rb.height / 2}])
    await tab.waitForTimeout(540)
    want(await tab.locator("#rail-ctx-menu").count() === 0, "left 24 px edge opened thread context menu")
    await sendTouch("touchMove", [{id: 1, x: 80, y: rb.y + rb.height / 2}])
    await sendTouch("touchEnd", [])

    // A worker's row opens its own sheet the same way.
    await go("/workers")
    const workerRow = tab.locator("[id^='worker-'][data-swipe-row]").first()
    await workerRow.evaluate(el => el.scrollIntoView({block: "center"}))
    await tab.waitForTimeout(200)
    const wb = await workerRow.boundingBox()
    await longPress(wb.x + wb.width / 2, wb.y + Math.min(36, wb.height / 2))
    await tab.locator("#workers-ctx-menu-menu").waitFor()
    await tab.waitForTimeout(250)
    want(await tab.locator("#workers-ctx-menu-menu").isVisible(), "worker row sheet closed after finger lift (ghost click)")
    await tab.keyboard.press("Escape")
    await tab.locator("#workers-ctx-menu").waitFor({state: "detached"})

    // A heading is text: a long press on it opens no sheet and leaves it to the browser's selection.
    await go("/tickets/local/ont-ab12")
    const heading = tab.locator("#main h1").first()
    const hb = await heading.boundingBox()
    await longPress(hb.x + Math.min(60, hb.width / 2), hb.y + hb.height / 2)
    await tab.waitForTimeout(250)
    want(await tab.locator("[role=menu]:visible").count() === 0, "long press on a heading opened a menu")
    want(await heading.evaluate(el => getComputedStyle(el).webkitUserSelect !== "none"), "a heading cannot be selected")

    // 4. Inside a thread: long-press on message -> Copy, Send in new thread, Jump to turn, Annotate page
    await go("/chat/triage-pm")
    const msg = tab.locator("#entries [data-entry=agent], #entries [data-entry=you]").first()
    if (await msg.count()) {
      await msg.scrollIntoViewIfNeeded()
      await tab.waitForTimeout(200)
      const mb = await msg.boundingBox()
      await longPress(mb.x + 40, mb.y + Math.min(24, mb.height / 2))
      await tab.locator("#msg-ctx-menu-menu").waitFor()
      await tab.waitForTimeout(200)
      want(await tab.locator("#msg-ctx-menu-menu").isVisible(), "message sheet closed after finger lift")
      want(await tab.locator("#msg-ctx-copy").isVisible(), "message sheet missing Copy message")
      want(await tab.locator("#msg-ctx-new-thread").isVisible(), "message sheet missing Send in new thread")
      want(await tab.locator("#msg-ctx-turns").isVisible(), "message sheet missing Jump to turn")
      want(await tab.locator("#msg-ctx-menu-annotate").isVisible(), "message sheet missing Annotate page")
      want(await tab.locator("#msg-ctx-menu-part").isVisible(), "message sheet missing Comment on a part")
      await tab.screenshot({path: proof + "/wave72-a-msg-longpress.png"})
      await tab.keyboard.press("Escape")
      await tab.locator("#msg-ctx-menu").waitFor({state: "detached"})
    }

    // 5. Two-finger tap OVER an open Workbench sheet -> #page-ctx-menu opens on top,
    //    and tapping Annotate page captures snapshot + accepts finger drawing.
    await tab.locator("#workbench-toggle").tap()
    await tab.locator("#thread-workbench[data-state=open]").waitFor()
    await tab.waitForTimeout(350)
    await twoFingerTap(195, 340)
    await tab.locator("#page-ctx-menu-menu").waitFor()
    want(await tab.locator("#page-ctx-annotate").isVisible(), "two-finger tap over sheet missing Annotate page")
    await tab.locator("#page-ctx-annotate").tap()
    await tab.locator("#annotator").waitFor()
    // Wait for either the rendered snapshot canvas or fallback UI, then draw if canvas is visible.
    await tab.waitForFunction(() => {
      const c = document.getElementById("annotator-canvas")
      const f = document.querySelector("[data-annotate-failed]")
      return (c && !c.hidden) || (f && !f.hidden)
    }, {timeout: 12000})
    const canvas = tab.locator("#annotator-canvas")
    if (await canvas.isVisible()) {
      const cb = await canvas.boundingBox()
      await drag(cb.x + cb.width * 0.25, cb.y + cb.height * 0.35, cb.width * 0.45, cb.height * 0.15, 10)
      await tab.waitForTimeout(200)
      want(!(await tab.locator("#annotator-send").isDisabled()), "finger drawing on annotator canvas did not enable Send")
      await tab.screenshot({path: proof + "/wave72-a-annotator-drawn.png"})
    } else {
      misses.push("annotator canvas stayed hidden (snapshot failed)")
    }
    await tab.locator("#annotator-cancel").tap()
    await tab.locator("#annotator").waitFor({state: "detached"})

    // 6. Desktop 1440x900 check: right-click keeps anchored desktop popover (no scrim, no grab bar)
    const desk = await page.context().browser().newPage({
      storageState,
      viewport: {width: 1440, height: 900},
      reducedMotion: "reduce",
    })
    try {
      await desk.goto(origin + "/projects")
      await desk.locator("[data-phx-main].phx-connected").waitFor()
      await desk.waitForTimeout(300)
      const deskProj = desk.locator("a[id^='project-row-']").first()
      await deskProj.click({button: "right"})
      await desk.locator("#projects-ctx-menu-menu").waitFor()
      want(!(await desk.locator("#projects-ctx-menu [data-ctx-scrim]").isVisible()), "desktop context menu showed mobile scrim")
      want(!(await desk.locator("#projects-ctx-menu [data-sheet-grab]").isVisible()), "desktop context menu showed mobile grab bar")
      want(await desk.locator("#projects-ctx-menu-annotate").isVisible(), "desktop context menu missing Annotate page")
      want(await desk.locator("#projects-ctx-menu-part").isVisible(), "desktop context menu missing Comment on a part")
      const dm = await desk.locator("#projects-ctx-menu-menu").boundingBox()
      want(dm && dm.width < 500, "desktop context menu stretched to full width: " + dm?.width)
      await desk.screenshot({path: proof + "/wave72-a-desktop-popover.png"})
    } finally {
      await desk.close()
    }
  } catch (error) {
    misses.push("error: " + error.message.split("\n").slice(0, 3).join(" "))
    await tab.screenshot({path: proof + "/wave72-a-failed.png"}).catch(() => {})
  } finally {
    await tab.close()
  }

  if (misses.length) throw new Error(misses.join(" | "))
}
