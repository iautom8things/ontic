// Run with playwright-cli run-code on a signed-in thread with Artifacts.
async page => {
  page.setDefaultTimeout(15000)
  const check = (ok, message) => { if (!ok) throw new Error(message) }
  await page.locator("#artifacts-toggle").evaluate(button => button.click())
  await page.locator("#page-overlays #artifacts-sheet").waitFor()
  const scrim = await page.locator("#artifacts-sheet-scrim").boundingBox()
  check(scrim.x === 0 && scrim.width === page.viewportSize().width, "Scrim missed the rail")
  const request = page.waitForRequest(req => req.url().endsWith("/snaps/page"))
  await page.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap")))
  check((await request).postDataJSON().overlay === "artifacts", "Missing drawer")
  await page.locator("#annotator-note").waitFor()
  await page.locator("#annotator-use").waitFor()
  await page.locator("#annotator-comment").fill("Keep this comment")
  const image = await page.screenshot({scale: "css"})
  await page.locator("#annotator-file").setInputFiles({name: "device.png", mimeType: "image/png", buffer: image})
  await page.locator("#annotator-note").waitFor({state: "detached"})
  const canvas = page.locator("#annotator-canvas")
  const width = await canvas.evaluate(el => el.width)
  check(width === page.viewportSize().width, "Device screenshot did not replace the fresh render")
  const rect = await canvas.boundingBox()
  await page.mouse.move(rect.x + 12, rect.y + 12)
  await page.mouse.down()
  await page.mouse.move(rect.x + 50, rect.y + 50)
  await page.mouse.up()
  check(await page.locator("#annotator-undo").isEnabled(), "Could not draw on screenshot")
  const drawing = await canvas.evaluate(el => el.toDataURL())
  const pasteItem = width => page.evaluate(async width => {
    const paste = value => {
      const event = new Event("paste", {bubbles: true, cancelable: true})
      Object.defineProperty(event, "clipboardData", {value})
      document.querySelector("#annotator-comment").dispatchEvent(event)
    }
    paste(null)
    const source = document.createElement("canvas")
    source.width = width
    const blob = width ? await new Promise(resolve => source.toBlob(resolve)) : new Blob([new Uint8Array(25000001)])
    const file = new File([blob], "paste.png", {type: "image/png"})
    paste({files: [], items: [{kind: "file", type: file.type, getAsFile: () => file}]})
  }, width)
  const error = page.locator("#annotator-import-error")
  await pasteItem(0)
  await error.waitFor()
  check(await canvas.evaluate(el => el.toDataURL()) === drawing, "Rejected import discarded the drawing")
  for (const response of [{status: 503}, {status: 200, contentType: "image/png", body: "invalid PNG"}]) {
    await page.route("**/snaps/page", route => route.fulfill(response), {times: 1})
    await page.locator("#annotator-area [data-value=full]").click()
    await page.locator("#annotator-retry").waitFor()
    check(await error.isHidden(), "Stale import error")
    await page.locator("#annotator-area [data-value=viewport]").click()
    await canvas.waitFor()
    check(await canvas.evaluate(el => el.toDataURL()) === drawing, "Failed capture discarded the drawing")
    check(await page.locator("#annotator-note").isHidden(), "Restored screenshot labeled as fresh")
  }
  // Fail after decode, first on the scaling canvas and then on the visible one.
  for (const scaling of [true, false]) {
    await page.evaluate(async scaling => {
      const source = document.createElement("canvas")
      source.width = 5000
      const blob = await new Promise(resolve => source.toBlob(resolve))
      const fetch = window.fetch
      window.fetch = (url, options) => {
        if (url !== "/snaps/page") return fetch(url, options)
        window.fetch = fetch
        return Promise.resolve(new Response(blob))
      }
      const proto = CanvasRenderingContext2D.prototype
      const draw = proto.drawImage
      proto.drawImage = function(...args) {
        if (scaling ? args[0].naturalWidth === 5000 : this.canvas.id === "annotator-canvas") {
          proto.drawImage = draw
          throw new Error("Canvas allocation failed")
        }
        return draw.apply(this, args)
      }
    }, scaling)
    await page.locator("#annotator-area-full").click()
    await page.locator("#annotator-retry").waitFor()
    await page.locator("#annotator-area-viewport").click()
    await canvas.waitFor()
    check(await canvas.evaluate(el => el.toDataURL()) === drawing, "Canvas failure discarded the drawing")
    check(await page.locator("#annotator-note").isHidden(), "Canvas failure changed the notice")
    const chip = await page.locator("#page-snap").evaluate(el => window.liveSocket.main.getHook(el).chip())
    check(!chip.fresh && !chip.full, "Canvas failure changed attachment metadata")
  }
  await pasteItem(5000)
  await page.waitForFunction(() => document.querySelector("#annotator-canvas").width === 4096)
  await page.evaluate(async () => {
    const source = document.createElement("canvas")
    source.width = 512
    const blob = await new Promise(resolve => source.toBlob(resolve))
    const data = new DataTransfer()
    data.items.add(new File([blob], "paste.png", {type: "image/png"}))
    const event = new Event("paste", {bubbles: true, cancelable: true})
    Object.defineProperty(event, "clipboardData", {value: data})
    document.querySelector("#annotator-comment").dispatchEvent(event)
  })
  await page.waitForFunction(() => document.querySelector("#annotator-canvas").width === 512)
  check(await page.locator("#annotator-undo").isDisabled(), "Paste retained old strokes")
  check(await page.locator("#annotator-comment").inputValue() === "Keep this comment", "Comment lost")
  const pasted = await canvas.evaluate(el => el.toDataURL())
  await page.locator("#annotator-file").evaluate(input => {
    const data = new DataTransfer()
    const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="0" height="0"/>'
    data.items.add(new File([svg], "empty.svg", {type: "image/svg+xml"}))
    input.files = data.files
    input.dispatchEvent(new Event("change"))
  })
  await error.waitFor()
  check(await canvas.evaluate(el => el.toDataURL()) === pasted, "Empty SVG replaced the drawing")
  await page.locator("#annotator-body").evaluate(el => {
    const source = document.createElement("canvas")
    source.width = 5000
    source.height = 1000
    const detail = {src: source.toDataURL(), boxes: [{x: 2500, y: 500, w: 1000, h: 250}]}
    el.dispatchEvent(new CustomEvent("annotator:image", {detail}))
  })
  await page.waitForFunction(() => document.querySelector("#annotator-canvas").width === 4096)
  check(await canvas.evaluate(el => {
    const marked = (x, y) => el.getContext("2d").getImageData(x, y, 1, 1).data[3] > 0
    return el.height === 819 && marked(2048, 410) && marked(2867, 614)
  }), "Capture and selection were scaled differently")
  const controls = page.locator("#annotator").locator("a[href], button, input, select, textarea")
  for (const backwards of [false, true]) {
    await controls.evaluateAll((els, backwards) => {
      const items = els.filter(el => el.getClientRects().length && !el.disabled && el.tabIndex >= 0)
      items.at(backwards ? 0 : -1).focus()
    }, backwards)
    await page.keyboard.press(backwards ? "Shift+Tab" : "Tab")
    check(await page.evaluate(() => !!document.activeElement.closest("#annotator")), "Tab escaped the annotator")
  }
  await page.keyboard.press("Escape")
  await page.locator("#annotator").waitFor({state: "hidden"})
  check(await page.locator("#artifacts-sheet").isVisible(), "Escape closed the underlying drawer")
  return true
}
