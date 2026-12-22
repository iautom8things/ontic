// Run with playwright-cli run-code on a signed-in page in a dev lane.
// Covers ontic.web.shell.req.page_annotator.
async page => {
  const canvas = page.locator("#annotator-canvas")
  const pixels = () => canvas.evaluate(el => el.toDataURL())
  const check = (ok, message) => { if (!ok) throw new Error(message) }
  const native = (target, detail, repeat = false) => target.evaluate((el, {detail, repeat}) => {
    const event = new CustomEvent("ontic:menu", {detail, bubbles: true, composed: true, cancelable: true})
    event.repeat = repeat
    return !el.dispatchEvent(event)
  }, {detail, repeat})
  const undo = page.locator("#annotator-undo")
  const shortcut = (redo = false, options = {}) => page.evaluate(({redo, wrongModifier = false, repeat, field}) => {
    const mac = /mac|iphone|ipad|ios/i.test(navigator.userAgentData?.platform || navigator.platform)
    const meta = mac !== wrongModifier
    let target = document.activeElement
    const host = document.createElement("div")
    if (field) {
      document.querySelector("#annotator-body").appendChild(host)
      if (field === "shadow") {
        target = host.attachShadow({mode: "open"}).appendChild(document.createElement("input"))
      } else {
        host.contentEditable = "true"
        target = host.appendChild(document.createElement("span"))
      }
    }
    const consumed = !target.dispatchEvent(new KeyboardEvent("keydown", {
      key: redo ? "Z" : "z", shiftKey: redo, metaKey: meta, ctrlKey: !meta,
      bubbles: true, cancelable: true, composed: true, repeat,
    }))
    host.remove()
    return consumed
  }, {redo, ...options})

  await page.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
  await canvas.waitFor({timeout: 15000})
  const comment = page.locator("#annotator-comment")
  await comment.fill("Keep my text")
  const draw = async () => {
    const {x, y, width, height} = await canvas.boundingBox()
    await page.mouse.move(x + width / 3, y + height / 3)
    await page.mouse.down()
    await page.mouse.move(x + width / 2, y + height / 2)
    await page.mouse.up()
  }
  const original = await pixels()
  check(await undo.isDisabled(), "Empty picture allows Undo")
  const drag = async (from, to) => {
    await page.mouse.move(...from)
    await page.mouse.down()
    await page.mouse.move(...to, {steps: 6})
    await page.mouse.up()
  }
  const {x, y, width, height} = await canvas.boundingBox()
  const a = [x + width / 3, y + height / 3]
  const b = [x + width / 2, y + height / 2]
  const center = [(a[0]+b[0])/2, (a[1]+b[1])/2]
  for (const tool of ["pen", "box", "circle", "arrow"]) {
    await page.locator("#annotator-tool-" + tool).click()
    await page.locator("#annotator-color-annotate").click()
    await drag(a,b)
    const created = await pixels()
    check(created !== original, tool + " creation")
    if (tool === "pen") {
      check(!await native(comment, "undo") && await pixels() === created, "comment keeps native undo")
      check(await native(canvas, "undo", true) && await pixels() === created, "held native Undo")
      check(await native(canvas, "undo") && await pixels() === original, "Edit Undo removes one stroke")
      check(await native(canvas, "redo") && await pixels() === created, "Edit Redo restores one stroke")
    }
    let grab = center
    if (tool === "box" || tool === "circle") {
      // Draw through the empty interior. Removing just the inner stroke
      // must leave the original outline in exactly the same place.
      await page.locator("#annotator-tool-pen").click()
      await drag([center[0]-12,center[1]], [center[0]+12,center[1]])
      check(await pixels() !== created, tool + " interior stroke")
      await page.mouse.click(...center)
      await page.keyboard.press("Delete")
      check(await pixels() === created, tool + " moved instead of accepting an inner stroke")

      // Grab between handles, a quarter of the way along the top.
      const top = tool === "box" ? a[1] : center[1] - Math.sqrt(3) * (b[1]-a[1])/4
      grab = [(a[0]+center[0])/2, top]
      check(await shortcut() && await shortcut() && await pixels() === created, tool + " inner history")
    }
    await page.mouse.click(...grab)
    const selected = await pixels()
    check(selected !== created, tool + " handles")
    await page.locator("#annotator-color-switch-on").click()
    const blue = await pixels()
    check(blue !== selected, tool + " recolor")
    await drag(grab,[grab[0]+20,grab[1]])
    const moved = await pixels()
    check(moved !== blue, tool + " move")
    await drag([b[0]+20,b[1]], [b[0]+44,b[1]+16])
    const resized = await pixels()
    check(resized !== moved, tool + " resize")
    await page.keyboard.press(tool === "arrow" ? "Backspace" : "Delete")
    check(await pixels() === original && await undo.isEnabled(), tool + " deletion")
    await undo.click()
    check(await pixels() === resized, tool + " undo delete")
    for (const expected of [moved,blue,selected,original]) {
      check(await shortcut() && await pixels() === expected, tool + " edit history")
    }
  }
  await page.locator("#annotator-tool-pen").click()
  await page.locator("#annotator-color-annotate").click()
  await draw()
  const drawn = await pixels()
  check(drawn !== original, "Missing stroke")
  check(await undo.isEnabled(), "Drawing did not enable Undo")
  check(!await shortcut(false, {wrongModifier: true}), "Wrong platform modifier")
  check(!await shortcut(false, {repeat: true}) && await pixels() === drawn, "Repeated undo")
  for (const field of ["nested", "shadow"]) {
    check(!await shortcut(false, {field}) && !await shortcut(true, {field}), field + " text history")
  }
  check(await shortcut() && await pixels() === original, "Undo after typing and drawing")
  check(await undo.isDisabled(), "Undo stayed enabled after last stroke")
  check(!await shortcut(true, {repeat: true}) && await pixels() === original, "Repeated redo")
  check(await shortcut(true) && await pixels() === drawn, "Redo")
  check(await undo.isEnabled(), "Redo did not enable Undo")
  await comment.focus()
  check(!await shortcut() && !await shortcut(true) && await pixels() === drawn, "Caption undo")
  await page.locator("#annotator-destination-other").click()
  await page.locator("#annotator-find input").first().focus()
  check(!await shortcut() && await pixels() === drawn, "Search field undo")
  await page.locator("#annotator-undo").click()
  check(await pixels() === original, "Toolbar undo")
  await page.locator("#annotator-tool-circle").click()
  await draw()
  const circle = await pixels()
  check(circle !== original && circle !== drawn, "Circle tool")
  await shortcut(true)
  check(await pixels() === circle, "New stroke must discard redo")
  await page.locator("#annotator-tool-box").click()
  await draw()
  const both = await pixels()
  check(both !== circle, "Second stroke")
  check(await shortcut() && await pixels() === circle, "Undo must preserve the first stroke")
  await page.locator("#annotator-clear").click()
  check(await undo.isEnabled() && await pixels() === original, "Clear must be undoable")
  check(await shortcut(true) && await pixels() === original, "Clear must discard redo")

  check(await shortcut() && await pixels() === circle, "Undo Clear")
  check(await shortcut(true) && await pixels() === original, "Redo Clear")
  await page.locator("#annotator-clear").click()
  await undo.click()
  check(await pixels() === circle, "Empty Clear consumed an undo step")
  await page.locator("#annotator-tool-box").click()
  await draw()
  await page.locator("#annotator-clear").click()
  check(await pixels() === original, "Clear left strokes behind")
  await undo.click()
  check(await pixels() === both, "Toolbar Undo must restore every cleared stroke")
  // Leave a stroke on each history stack and hold capture until after the clicks.
  check(await shortcut() && await pixels() === circle, "Missing stroke before capture")
  const body = page.locator("#annotator-body")
  await body.evaluate(el => el.addEventListener("annotator:area", e => e.stopPropagation(), {once: true}))
  await page.locator("#annotator-area-full").click()
  await page.locator("[data-annotate-wait]").waitFor()
  check(await undo.isDisabled(), "Undo enabled during capture")
  await undo.dispatchEvent("click")
  await page.locator("#annotator-clear").click()
  await body.dispatchEvent("annotator:failed")
  await page.locator("#annotator-retry").waitFor()
  check(await undo.isDisabled(), "Undo enabled after capture failed")
  await page.locator("#annotator-area-viewport").click()
  await canvas.waitFor()
  check(await undo.isEnabled(), "Recovered drawing lost Undo")
  check(await pixels() === circle && await comment.inputValue() === "Keep my text", "Failed capture lost work")
  check(await shortcut(true) && await pixels() === both, "Restored drawing lost redo")
  check(await shortcut() && await pixels() === circle, "Restored drawing lost undo")
  check(await shortcut() && await pixels() === original, "Original stroke missing from history")
  check(await shortcut(true) && await pixels() === circle, "Expected a pending box redo")

  await body.dispatchEvent("annotator:wait")
  await body.evaluate((el, src) => {
    el.dispatchEvent(new CustomEvent("annotator:image", {detail: {src}}))
  }, original)
  await canvas.waitFor()
  check(await shortcut(true) && await pixels() === original, "Redo leaked across pictures")
  check(await undo.isDisabled(), "Replacement inherited Undo")

  const frame = await canvas.boundingBox()
  const scale = await canvas.evaluate(el => el.width / el.getBoundingClientRect().width)
  const box = {x: 40 * scale, y: 40 * scale, w: 100 * scale, h: 28 * scale}
  await body.dispatchEvent("annotator:failed")
  await body.evaluate(el => el.addEventListener("annotator:area", e => e.stopPropagation(), {once: true}))
  await page.locator("#annotator-retry").click()
  await page.locator("[data-annotate-wait]").waitFor()
  await body.evaluate((el, detail) => {
    el.dispatchEvent(new CustomEvent("annotator:image", {detail}))
  }, {src: original, boxes: [box]})
  await canvas.waitFor()
  const picked = await pixels()
  check(picked !== original && await undo.isEnabled(), "Picked box missing from history")
  await undo.click()
  check(await undo.isDisabled() && await pixels() === original, "Undo picked box")
  check(await shortcut(true) && await undo.isEnabled() && await pixels() === picked, "Redo picked box")
  // A 16px touch target used to cover the entire 28px-tall picked box.
  // Chromium routes these contacts through real pointer capture.
  const session = await page.context().newCDPSession(page)
  const touch = (type, x, y) => session.send("Input.dispatchTouchEvent", {
    type, touchPoints: type === "touchEnd" ? [] : [{x: frame.x + x, y: frame.y + y}],
  })
  try {
    await page.locator("#annotator-tool-pen").click()
    await touch("touchStart", 90, 54)
    await touch("touchMove", 115, 54)
    await touch("touchEnd")
    check(await pixels() !== picked, "Touch did not draw inside the picked box")
    await page.mouse.click(frame.x + 102, frame.y + 54)
    await page.keyboard.press("Delete")
    check(await pixels() === picked, "Center touch moved the picked box")

    await touch("touchStart", 65, 40)
    await touch("touchMove", 65, 90)
    await touch("touchEnd")
    check(await pixels() !== picked, "Touch did not move the border")
    await page.locator("#annotator-tool-pen").click()
    await page.mouse.click(frame.x + 65, frame.y + 118)
    await page.keyboard.press("Delete")
    check(await pixels() === original, "Border drag did not move the opposite edge")
  } finally {
    await session.detach()
  }
  await page.keyboard.press("Escape")
  await canvas.waitFor({state: "detached"})
  check(!await shortcut(), "Closed annotator consumed undo")

  // Supply the native bridge on a second open. Return exactly what the
  // bridge saw on the canvas so a baked-in handle changes the result.
  // Mount the shortcut hook with a native menu and record its reports.
  await page.addInitScript(() => {
    if (!sessionStorage.getItem("menu-probe")) return
    sessionStorage.removeItem("menu-probe")
    window.webkit = {messageHandlers: {onticMenu: {postMessage: state => window.menuState = state}}}
  })
  await page.evaluate(() => sessionStorage.setItem("menu-probe", "1"))
  await page.reload()
  const expectMenu = expected => page.waitForFunction(expected =>
    Object.entries(expected).every(([key, value]) => window.menuState?.[key] === value), expected)
  await expectMenu({mounted: true, ownsEdit: false})
  await page.evaluate(src => {
    window.webkit.messageHandlers.onticSnap = {postMessage: async () => {
      const current = document.querySelector("#annotator-canvas")
      if (!current) return src.split(",")[1]
      if ("snapping" in document.documentElement.dataset) throw Error("Editor hidden")
      if (!window.retryCamera) {
        window.retryCamera = true
        throw Error("Capture failed")
      }
      return current.toDataURL().split(",")[1]
    }}
  }, original)
  try {
    await page.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
    await canvas.waitFor()
    await comment.fill("Keep my text")
    await expectMenu({canBack: false, canForward: false, ownsEdit: false})
    await page.locator("#annotator-tool-box").click()
    await draw()
    await expectMenu({ownsEdit: true, canUndo: true, canRedo: false})
    await native(canvas, "undo")
    await expectMenu({ownsEdit: true, canUndo: false, canRedo: true})
    await native(canvas, "redo")
    await expectMenu({canUndo: true, canRedo: false})
    await comment.focus()
    await expectMenu({ownsEdit: false, canUndo: false, canRedo: false})
    await canvas.focus()
    await expectMenu({ownsEdit: true, canUndo: true})
    const clean = await pixels()
    check(clean !== original, "Camera setup missing box")
    const rect = await canvas.boundingBox()
    await page.mouse.click(rect.x + rect.width / 3, rect.y + rect.height / 3)
    const selected = await pixels()
    check(selected !== clean, "Camera setup missing handles")
    const camera = page.locator("#annotator-camera")
    await camera.click()
    await page.locator("#annotator-camera-error").waitFor()
    check(await pixels() === selected, "Failed camera lost selection")
    await camera.click()
    await page.waitForFunction(() => document.querySelector("#annotator-undo").disabled)
    check(await pixels() === clean, "Camera captured handles or lost strokes")
    check(await comment.inputValue() === "Keep my text", "Camera cleared the comment")
    await page.evaluate(() => { window.retryCamera = false })
    await camera.click()
    const error = page.locator("#annotator-camera-error")
    await error.waitFor()
    await body.evaluate(el => el.addEventListener("annotator:area", e => e.stopPropagation(), {once: true}))
    await page.locator("#annotator-area-full").click()
    check(await error.isHidden(), "Camera error survived area change")
    await canvas.waitFor({state: "hidden"})
    await expectMenu({ownsEdit: true, canUndo: false, canRedo: false})
    await page.keyboard.press("Escape")
    await canvas.waitFor({state: "detached"})
    await expectMenu({ownsEdit: false})
    check(!await native(page.locator("body"), "undo"), "closed drawer releases native undo")
  } finally {
    await page.evaluate(() => { delete window.webkit; delete window.retryCamera; delete window.menuState })
  }
}
