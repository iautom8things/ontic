// Phone touch row swipes, LiveView mid-swipe preservation, keyboard dismiss,
// right-edge Workbench open, phone sheet swipe-down, and desktop non-interference:
// 1. Phone thread rows (/threads): left 24 px edge ignored for Safari back swipe;
//    swipe right reveals Pin + Snooze (tap/full swipe toggles Pin with Undo);
//    swipe left reveals Snooze + Archive (full swipe archives immediately with Undo).
// 1b. LiveView morphdom patches while a swipe tray is open or during an active
//     full-swipe drag preserve the tray when actions stay valid and abort cleanly
//     with zero invisible archive when the row moves or changes actions.
// 2. Phone thread (/chat/triage-pm): tapping messages body or dragging down into
//    composer dismisses keyboard; swiping left from the right side (both within 32 px
//    and inboard past Safari's right-edge forward zone) opens Workbench;
//    swiping down on Workbench body scrolled to top closes it cleanly.
// 3. Phone worker rows (/workers): swipe left on local stuck/ended worker reveals
//    explicit Dismiss without auto-committing on full swipe; tapping Dismiss supports Undo.
// 4. Desktop (1440x900): row swipes stay strictly touch/phone-only. Desktop #rail-scroll
//    carries zero swipe attributes, mouse drag and trackpad horizontal wheel on #rail-scroll
//    and /workers never open trays or archive/dismiss rows, and desktop prose and worker
//    card text selection remain intact.
async (page, {act}) => {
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

  const drag = async (x0, y0, dx, dy, steps = 10, pauseEnd = 0) => {
    await sendTouch("touchStart", [{id: 1, x: x0, y: y0}])
    for (let i = 1; i <= steps; i++) {
      await tab.waitForTimeout(16)
      await sendTouch("touchMove", [{id: 1, x: x0 + (dx * i) / steps, y: y0 + (dy * i) / steps}])
    }
    if (pauseEnd) await tab.waitForTimeout(pauseEnd)
    await sendTouch("touchEnd", [])
  }

  const go = async (p, path) => {
    await p.goto(origin + path)
    await p.locator("[data-phx-main].phx-connected").waitFor()
    await p.waitForTimeout(450)
  }

  try {
    // 1. Phone thread rows on /threads, on a thread of its own that nothing pinned or put to sleep
    await act("seed-swipe-thread")
    await go(tab, "/threads")
    want(await tab.locator(".o-swipe-tray").count() === 0, "phone swipe tray existed at rest")
    const swipeRow = tab.locator(".o-triage-row[data-swipe-right~='pin'][data-swipe-left*='archive']", {hasText: "Deck swab rota"}).first()
    await swipeRow.waitFor()
    await swipeRow.evaluate(el => el.scrollIntoView({block: "center"}))
    await tab.waitForTimeout(200)
    const rowId = await swipeRow.getAttribute("data-swipe-row")
    const rb = await swipeRow.boundingBox()

    // Left 24 px edge drag must NOT open swipe tray.
    await drag(10, rb.y + rb.height / 2, 120, 0, 8, 60)
    want(await tab.locator(".o-swipe-tray").count() === 0, "left 24 px edge triggered row swipe")

    // Vertical scroll gesture must NOT trigger horizontal swipe tray.
    await drag(195, rb.y + rb.height / 2, 12, -120, 8, 40)
    want(await tab.locator(".o-swipe-tray").count() === 0, "vertical scroll triggered row swipe")

    // Partial swipe right -> Pin + Snooze.
    await swipeRow.evaluate(el => el.scrollIntoView({block: "center"}))
    await tab.waitForTimeout(200)
    const rbR = await swipeRow.boundingBox()
    await drag(64, rbR.y + rbR.height / 2, 130, 0, 10, 120)
    await tab.locator(".o-swipe-tray[data-side=right]").waitFor()
    want(await tab.locator(".o-swipe-btn[data-swipe-action=pin]").isVisible(), "swipe right missing Pin")
    want(await tab.locator(".o-swipe-btn[data-swipe-action=snooze]").isVisible(), "swipe right missing Snooze")
    await tab.screenshot({path: proof + "/wave73-b-thread-swipe-right.png"})

    // Tap Pin -> Undo toast -> Undo restores unpinned state.
    await tab.locator(".o-swipe-btn[data-swipe-action=pin]").tap()
    await tab.locator("#toast-info-undo").waitFor()
    await tab.locator("#toast-info-undo").tap()
    await tab.waitForTimeout(450)

    // Partial swipe left -> Snooze + Archive (capture light + dark open-tray proofs for review).
    const targetRow = tab.locator(`.o-triage-row[data-swipe-row="${rowId}"]`)
    await targetRow.waitFor()
    await targetRow.evaluate(el => el.scrollIntoView({block: "center"}))
    await tab.waitForTimeout(200)
    const rbL = await targetRow.boundingBox()
    await drag(rbL.x + rbL.width - 36, rbL.y + rbL.height / 2, -135, 0, 10, 120)
    await tab.locator(".o-swipe-tray[data-side=left]").waitFor()
    want(await tab.locator(".o-swipe-btn[data-swipe-action=snooze]").isVisible(), "swipe left missing Snooze")
    want(await tab.locator(".o-swipe-btn[data-swipe-action=archive]").isVisible(), "swipe left missing Archive")
    await tab.screenshot({path: proof + "/wave73-b-thread-swipe-left.png"})
    await tab.screenshot({path: proof + "/wave73-b-open-tray-light.png"})

    // Switch theme to dark while tray stays open to capture dark-mode open-tray proof, then restore light.
    await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: "dark"}})))
    await tab.waitForTimeout(200)
    await tab.screenshot({path: proof + "/wave73-b-open-tray-dark.png"})
    await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: "light"}})))
    await tab.waitForTimeout(200)

    // 1b. LiveView morphdom patch while swipe tray is open AND during an active full-swipe drag:
    //     a second tab renames the SAME row via LiveView + PubSub, forcing morphdom to patch it.
    const peerTab = await page.context().browser().newPage({
      storageState,
      viewport: {width: 1440, height: 900},
      reducedMotion: "reduce",
    })
    peerTab.setDefaultTimeout(15000)
    try {
      await go(peerTab, "/projects")
      const originalTitle = (await targetRow.locator("[data-name]").innerText()).trim()
      const renameRowViaPeer = async nextTitle => {
        const peerRow = peerTab.locator(`#rail-scroll #${rowId}`)
        await peerRow.waitFor()
        await peerRow.click({button: "right"})
        await peerTab.locator("#rail-ctx-rename").click()
        await peerTab.locator("#rail-ctx-rename-form input[name='title']").fill(nextTitle)
        await peerTab.locator("#rail-ctx-rename-form button[type='submit']").click()
        await peerTab.locator("#rail-ctx-rename-form").waitFor({state: "detached"})
      }

      // Case A: LiveView patches the open-tray row -> tray, data-swiping, and --swipe-x survive intact.
      const patchedTitle = originalTitle + " patched"
      await renameRowViaPeer(patchedTitle)
      await tab.waitForFunction(({id, title}) => {
        const el = document.querySelector(`.o-triage-row[data-swipe-row="${id}"] [data-name]`)
        return Boolean(el && el.textContent.includes(title))
      }, {id: rowId, title: patchedTitle})
      const openAfterPatch = await tab.evaluate(id => {
        const r = document.querySelector(`.o-triage-row[data-swipe-row="${id}"]`)
        const t = r?.querySelector(":scope > [data-swipe-tray][data-side='left']")
        return {
          swiping: Boolean(r?.hasAttribute("data-swiping")),
          x: r?.style.getPropertyValue("--swipe-x") || "",
          tray: Boolean(t && t.isConnected),
        }
      }, rowId)
      want(openAfterPatch.swiping && openAfterPatch.tray && openAfterPatch.x !== "", "LiveView patch stripped open swipe tray: " + JSON.stringify(openAfterPatch))

      // Tap row body to close the preserved open tray cleanly without navigating.
      await sendTouch("touchStart", [{id: 1, x: 40, y: rbL.y + rbL.height / 2}])
      await tab.waitForTimeout(40)
      await sendTouch("touchEnd", [])
      await tab.waitForTimeout(300)
      want(tab.url().endsWith("/threads"), "tapping preserved open swipe row navigated away")

      // Case B: LiveView patches the row MID-DRAG (finger held past full-swipe mark) -> tray survives and commits cleanly on lift.
      const rbMid = await targetRow.boundingBox()
      await sendTouch("touchStart", [{id: 1, x: rbMid.x + rbMid.width - 36, y: rbMid.y + rbMid.height / 2}])
      for (let i = 1; i <= 10; i++) {
        await tab.waitForTimeout(16)
        await sendTouch("touchMove", [{id: 1, x: rbMid.x + rbMid.width - 36 - (250 * i) / 10, y: rbMid.y + rbMid.height / 2}])
      }
      await tab.locator(`.o-triage-row[data-swipe-row="${rowId}"] .o-swipe-tray[data-full="true"]`).waitFor()
      await renameRowViaPeer(originalTitle)
      await tab.waitForFunction(({id, title}) => {
        const el = document.querySelector(`.o-triage-row[data-swipe-row="${id}"] [data-name]`)
        return Boolean(el && el.textContent.trim() === title)
      }, {id: rowId, title: originalTitle})
      const midDragAfterPatch = await tab.evaluate(id => {
        const r = document.querySelector(`.o-triage-row[data-swipe-row="${id}"]`)
        const t = r?.querySelector(":scope > [data-swipe-tray][data-full='true']")
        return {
          swiping: Boolean(r?.hasAttribute("data-swiping")),
          x: r?.style.getPropertyValue("--swipe-x") || "",
          tray: Boolean(t && t.isConnected),
        }
      }, rowId)
      want(midDragAfterPatch.swiping && midDragAfterPatch.tray && midDragAfterPatch.x !== "", "LiveView patch stripped active mid-drag swipe tray: " + JSON.stringify(midDragAfterPatch))
      await sendTouch("touchEnd", [])
      await tab.locator("#toast-info-undo").waitFor()
      await tab.locator("#toast-info-undo").tap()
      await tab.locator(`.o-triage-row[data-swipe-row="${rowId}"]`).waitFor()

      // Case C: Row moves/changes swipe actions mid-drag (peer pins it while finger is held past full-swipe) ->
      //         drag aborts cleanly and lifting finger fires ZERO archive action.
      await tab.waitForTimeout(200)
      await targetRow.evaluate(el => el.scrollIntoView({block: "center"}))
      await tab.waitForTimeout(150)
      const rbAbort = await targetRow.boundingBox()
      await sendTouch("touchStart", [{id: 1, x: rbAbort.x + rbAbort.width - 36, y: rbAbort.y + rbAbort.height / 2}])
      for (let i = 1; i <= 10; i++) {
        await tab.waitForTimeout(16)
        await sendTouch("touchMove", [{id: 1, x: rbAbort.x + rbAbort.width - 36 - (250 * i) / 10, y: rbAbort.y + rbAbort.height / 2}])
      }
      await tab.locator(`.o-triage-row[data-swipe-row="${rowId}"] .o-swipe-tray[data-full="true"]`).waitFor()
      // Peer pins the row -> it moves into #threads-pins on tab (replacing the dragged node).
      await peerTab.locator(`#rail-scroll #${rowId}`).click({button: "right"})
      await peerTab.locator("#rail-ctx-pin").click()
      await tab.locator(`#threads-pins .o-triage-row[data-swipe-row="${rowId}"]`).waitFor()
      // Release finger on tab -> must NOT fire Archive!
      await sendTouch("touchEnd", [])
      await tab.waitForTimeout(400)
      want(await tab.locator(`#threads-pins .o-triage-row[data-swipe-row="${rowId}"]`).isVisible(), "releasing aborted mid-drag swipe unexpectedly archived moved row")
      want(await tab.locator("#toast-info-undo").count() === 0, "aborted mid-drag swipe fired an unexpected action toast")
      // Restore unpinned state via peerTab Undo.
      await peerTab.locator("#toast-info-undo").click()
      await tab.locator(`.o-triage-row[data-swipe-row="${rowId}"][data-swipe-right~='pin']`).waitFor()
    } finally {
      await peerTab.close()
    }

    // 2. Inside a thread on phone: keyboard dismiss, right-edge Workbench open, body swipe-down close
    await go(tab, "/chat/triage-pm")
    await tab.locator("#composer-input").tap()
    want(await tab.evaluate(() => document.activeElement?.id === "composer-input"), "composer did not focus")

    const msgArea = await tab.locator("#entries").boundingBox()
    await sendTouch("touchStart", [{id: 1, x: msgArea.x + msgArea.width - 20, y: Math.max(80, msgArea.y + 30)}])
    await tab.waitForTimeout(40)
    await sendTouch("touchEnd", [])
    await tab.waitForTimeout(150)
    want(await tab.evaluate(() => document.activeElement?.id !== "composer-input"), "tap on messages did not dismiss keyboard")

    await tab.locator("#composer-input").tap()
    want(await tab.evaluate(() => document.activeElement?.id === "composer-input"), "composer did not refocus")
    const dockBox = await tab.locator("#composer-dock").boundingBox()
    await drag(195, Math.max(90, dockBox.y - 70), 0, 100, 8)
    await tab.waitForTimeout(150)
    want(await tab.evaluate(() => document.activeElement?.id !== "composer-input"), "drag down into composer did not dismiss keyboard")

    await drag(380, 420, -140, 0, 10)
    await tab.locator("#thread-workbench[data-state=open]").waitFor()
    want(await tab.locator(".o-edge-cue").count() === 0, "stale edge cue remained after Workbench opened")
    await tab.waitForTimeout(350)
    await tab.screenshot({path: proof + "/wave73-b-workbench-edge-swipe.png"})

    const wbBox = await tab.locator("#thread-workbench").boundingBox()
    await drag(wbBox.x + wbBox.width / 2, wbBox.y + 120, 0, 320, 10)
    await tab.waitForFunction(() => {
      const s = document.querySelector("#thread-workbench")
      return !s || s.dataset.state !== "open"
    })
    await tab.waitForTimeout(250)

    // Starting inboard past Safari's 32 px forward-swipe edge (342 px on 390 px viewport)
    // still opens Workbench cleanly after closing it, then swipe-down closes it again.
    await drag(342, 420, -140, 0, 10)
    await tab.locator("#thread-workbench[data-state=open]").waitFor()
    want(await tab.locator(".o-edge-cue").count() === 0, "stale edge cue remained after inboard right swipe")
    await tab.waitForTimeout(250)
    const wbBox2 = await tab.locator("#thread-workbench").boundingBox()
    await drag(wbBox2.x + wbBox2.width / 2, wbBox2.y + 120, 0, 320, 10)
    await tab.waitForFunction(() => {
      const s = document.querySelector("#thread-workbench")
      return !s || s.dataset.state !== "open"
    })
    await tab.waitForTimeout(250)

    // 3. Phone workers page: swipe left on local stuck/ended worker reveals Dismiss
    //    (never auto-commits destructive dismiss on full swipe), tap Dismiss -> Undo restores.
    await go(tab, "/workers")
    const stuckWorker = tab.locator("[id^='worker-'][data-swipe-left='dismiss']").first()
    if (await stuckWorker.count()) {
      await stuckWorker.evaluate(el => el.scrollIntoView({block: "center"}))
      await tab.waitForTimeout(200)
      const wb = await stuckWorker.boundingBox()
      await drag(wb.x + wb.width - 30, wb.y + Math.min(36, wb.height / 2), -240, 0, 12, 80)
      await tab.locator(".o-swipe-btn[data-swipe-action=dismiss]").waitFor()
      want(await tab.locator("#toast-info-undo").count() === 0, "full swipe on worker auto-dismissed without tapping Dismiss")
      await tab.locator(".o-swipe-btn[data-swipe-action=dismiss]").tap()
      await tab.locator("#toast-info-undo").waitFor()
      await tab.locator("#toast-info-undo").tap()
      await tab.waitForTimeout(300)
    }

    // 4. Desktop 1440x900: row swipes remain strictly touch/phone-only (zero trays on
    //    mouse drag or trackpad horizontal wheel, prose and card text selection intact).
    const desk = await page.context().browser().newPage({
      storageState,
      viewport: {width: 1440, height: 900},
      reducedMotion: "reduce",
    })
    desk.setDefaultTimeout(15000)
    desk.on("pageerror", e => {
      if (!e.message.startsWith("ResizeObserver loop")) misses.push("desk pageerror: " + e.message.slice(0, 200))
    })

    const mouseDrag = async (x0, y0, dx, dy = 0, steps = 10) => {
      await desk.mouse.move(x0, y0)
      await desk.mouse.down()
      for (let i = 1; i <= steps; i++) {
        await desk.mouse.move(x0 + (dx * i) / steps, y0 + (dy * i) / steps)
        await desk.waitForTimeout(14)
      }
      await desk.mouse.up()
    }

    const sendWheelTicks = async (selector, deltas) => {
      return await desk.evaluate(({selector, deltas}) => {
        const el = document.querySelector(selector)
        if (!el) return {found: false, prevented: []}
        const r = el.getBoundingClientRect()
        const cx = r.left + r.width / 2
        const cy = r.top + r.height / 2
        const prevented = []
        for (const [deltaX, deltaY] of deltas) {
          const target = document.elementFromPoint(cx, cy) || el
          const ev = new WheelEvent("wheel", {
            bubbles: true,
            cancelable: true,
            deltaX,
            deltaY,
            deltaMode: 0,
            clientX: cx,
            clientY: cy,
          })
          target.dispatchEvent(ev)
          prevented.push(ev.defaultPrevented)
        }
        return {found: true, prevented}
      }, {selector, deltas})
    }

    try {
      await go(desk, "/chat/triage-pm")
      want(await desk.locator(".o-swipe-tray").count() === 0, "desktop rendered swipe tray at rest")
      want(await desk.locator("#rail-scroll[data-swipe-list]").count() === 0, "desktop #rail-scroll should not carry data-swipe-list")
      want(await desk.locator("#rail-scroll [data-swipe-row]").count() === 0, "desktop #rail-scroll rows should not carry data-swipe-row")

      // 4a. Desktop prose text selection inside #entries stays intact.
      const prose = desk.locator("#entries .md-prose p, #entries .md-prose, #entries p").first()
      if (await prose.count()) {
        await prose.scrollIntoViewIfNeeded()
        const pb = await prose.boundingBox()
        if (pb && pb.width > 40) {
          await mouseDrag(pb.x + 8, pb.y + Math.min(12, pb.height / 2), Math.min(140, pb.width - 16), 0, 8)
          const selected = await desk.evaluate(() => window.getSelection()?.toString().trim() || "")
          want(selected.length > 0, "desktop prose text selection failed")
          await desk.evaluate(() => window.getSelection()?.removeAllRanges())
        }
      }

      // 4b. Desktop #rail-scroll mouse drag and horizontal trackpad wheel must NOT open trays or archive rows.
      const deskRow = desk.locator("#rail-scroll .o-triage-row a[id^='thread-row-']").first()
      await deskRow.waitFor()
      await deskRow.evaluate(el => el.scrollIntoView({block: "center"}))
      await desk.waitForTimeout(200)
      const deskRowId = await deskRow.getAttribute("id")
      const drb = await deskRow.boundingBox()

      await mouseDrag(drb.x + 40, drb.y + drb.height / 2, 130, 0, 10)
      await mouseDrag(drb.x + drb.width - 24, drb.y + drb.height / 2, -160, 0, 10)
      await sendWheelTicks(`#rail-scroll #${deskRowId}`, [[40, 0], [40, 0], [40, 0]])
      await desk.waitForTimeout(200)
      want(await desk.locator(".o-swipe-tray").count() === 0, "desktop rail mouse drag or trackpad wheel opened a swipe tray")
      want(await desk.locator("#toast-info-undo").count() === 0, "desktop rail drag or wheel fired an unexpected archive/pin action")

      // 4c. Desktop /workers: mouse drag and trackpad horizontal wheel must NOT open trays or dismiss workers,
      //     and selecting card metadata text remains intact.
      await go(desk, "/workers")
      want(await desk.locator(".o-swipe-tray").count() === 0, "desktop /workers rendered swipe tray at rest")
      const deskWorker = desk.locator("[id^='worker-'][data-swipe-left='dismiss']").first()
      if (await deskWorker.count()) {
        await deskWorker.evaluate(el => el.scrollIntoView({block: "center"}))
        await desk.waitForTimeout(200)
        const workerId = await deskWorker.getAttribute("id")

        const runText = desk.locator(`#${workerId}-run`)
        if (await runText.count()) {
          const rtb = await runText.boundingBox()
          if (rtb && rtb.width > 40) {
            await mouseDrag(rtb.x + 6, rtb.y + rtb.height / 2, Math.min(120, rtb.width - 12), 0, 8)
            const sel = await desk.evaluate(() => window.getSelection()?.toString().trim() || "")
            want(sel.length > 0, "desktop worker card metadata text selection was blocked")
            await desk.evaluate(() => window.getSelection()?.removeAllRanges())
          }
        }

        const dwb = await deskWorker.boundingBox()
        await mouseDrag(dwb.x + dwb.width - 14, dwb.y + 12, -160, 0, 10)
        await sendWheelTicks(`#${workerId}`, [[40, 0], [40, 0], [40, 0]])
        await desk.waitForTimeout(200)
        want(await desk.locator(".o-swipe-tray").count() === 0, "desktop worker mouse drag or wheel opened a swipe tray")
        want(await desk.locator("#toast-info-undo").count() === 0, "desktop worker drag or wheel fired an unexpected dismiss")
      }
      await desk.screenshot({path: proof + "/wave73-b-desktop-workers.png"})
    } finally {
      await desk.close()
    }
  } catch (error) {
    misses.push("error: " + error.message.split("\n").slice(0, 3).join(" "))
    await tab.screenshot({path: proof + "/wave73-b-failed.png"}).catch(() => {})
  } finally {
    await tab.close()
  }

  if (misses.length) throw new Error(misses.join(" | "))
}
