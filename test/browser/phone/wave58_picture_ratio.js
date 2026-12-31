// A picture keeps its proportions in both viewers, the one of a question and the one of the thread:
// a tall and a wide one, as it opens, zoomed in and after Reset (ontic.attention.question_shows).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-pictures")
  // Circles, so that a picture out of proportion shows as one.
  const draw = ([width, height]) => page.evaluate(([width, height]) => {
    const canvas = document.createElement("canvas"), ink = canvas.getContext("2d")
    Object.assign(canvas, {width, height})
    ink.fillStyle = "#dbeafe"
    ink.fillRect(0, 0, width, height)
    const step = Math.min(width, height) / 2
    for (let x = step / 2; x < width; x += step) for (let y = step / 2; y < height; y += step) {
      ink.beginPath()
      ink.arc(x, y, step * 0.4, 0, 7)
      ink.fillStyle = (x + y) / step % 2 ? "#0f766e" : "#b45309"
      ink.fill()
    }
    return canvas.toDataURL("image/png").split(",")[1]
  }, [width, height])
  const sizes = {Tall: [536, 1500], Wide: [1800, 600]}, files = {}
  for (const name in sizes) files[name] = Buffer.from(await draw(sizes[name]), "base64")

  for (const [width, height] of [[1966, 1110], [1440, 900], [390, 844]]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height},
      colorScheme: "dark", hasTouch: phone, isMobile: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    let file
    await tab.route(url => /\/files\/a\/[^/?]+$/.test(url.pathname) && !url.search,
      route => route.fulfill({contentType: "image/png", body: files[file]}))
    // The picture is loaded, in proportion and no wider or taller than the window.
    const check = async (image, what) => {
      await tab.waitForFunction(([id, size]) => {
        const image = document.getElementById(id)
        return image?.complete && image.naturalWidth === size[0] && image.naturalHeight === size[1]
      }, [await image.getAttribute("id"), sizes[file]])
      await tab.waitForTimeout(300)
      const box = await image.evaluate(el => {
        const {width, height} = el.getBoundingClientRect()
        return {width, height, pan: el.parentElement.getBoundingClientRect().width}
      })
      const want = sizes[file][0] / sizes[file][1], off = box.width / box.height / want - 1
      const at = [width, file, what].join(" ")
      if (!(Math.abs(off) < 0.01)) misses.push(at + " is drawn " + Math.round(box.width) + " by " + Math.round(box.height))
      return {...box, at}
    }
    const both = async (image, reset, viewer) => {
      const fit = await check(image, viewer)
      if (fit.width > width || fit.height > height) misses.push(fit.at + " does not fit the window")
      await tab.screenshot({path: proof + "/wave58-" + viewer + "-" + file + "-" + width + ".png"})
      await image.dblclick()
      await reset.waitFor()
      const zoomed = await check(image, viewer + " zoomed")
      if (Math.abs(zoomed.width / fit.width - 3) > 0.03) misses.push(zoomed.at + " is not three times as large")
      await reset.click()
      await reset.waitFor({state: "hidden"})
      const back = await check(image, viewer + " after Reset")
      if (Math.abs(back.width - fit.width) > 1) misses.push(back.at + " has another size")
      return fit
    }
    try {
      await tab.goto(new URL("/chat/map-room", page.url()).href)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      const card = tab.locator("#entries section[data-marker][data-status=pending]")
      await card.waitFor()
      await tab.locator("#" + await card.getAttribute("id") + "-marker").click()
      for (file of ["Tall", "Wide"]) {
        await tab.locator(file === "Tall" ? "[aria-label='Open Tall.png']:visible" : "#about-next").first().click()
        const fit = await both(tab.locator("#about-body img[alt='" + file + ".png']"), tab.locator("#about-sheet-reset"), "question")
        if (Math.abs(fit.pan - fit.width) > 1) misses.push(fit.at + " is not centered")
      }

      for (file of ["Tall", "Wide"]) {
        await tab.goto(page.url())
        const thumb = tab.locator(".phx-connected #entries button[data-image]").first()
        await thumb.waitFor()
        await thumb.scrollIntoViewIfNeeded()
        await tab.waitForTimeout(600)
        const viewer = "#" + (await thumb.getAttribute("id")).replace(/-open$/, "")
        await thumb.click()
        await both(tab.locator(viewer + "-full"), tab.locator(viewer + "-reset"), "thread")
      }
    } catch (error) {
      misses.push(width + " " + file + ": " + error.message.slice(0, 300))
      await tab.screenshot({path: proof + "/wave58-failed-" + width + ".png"})
    } finally { await tab.close() }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
