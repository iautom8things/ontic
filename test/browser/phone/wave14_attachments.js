// Files of any type and size attach from the picker, survive a reload and keep the socket up.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const storageState = await page.context().storageState()
  for (const width of [1440, 390]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390
    const viewport = {width, height: 844}
    const tab = await page.context().browser().newPage({storageState, viewport, screen: viewport,
      hasTouch: phone, isMobile: phone, colorScheme, reducedMotion: "reduce"})
    tab.setDefaultTimeout(120000)
    const sockets = {page: 0, uploads: 0}
    tab.on("websocket", socket => {
      if (socket.url().includes("/live/websocket")) sockets.page++
      if (socket.url().includes("/live/uploads/websocket")) sockets.uploads++
    })
    const el = sel => tab.locator(sel)
    const check = (ok, why, data) => {
      if (!ok) throw Error([width, colorScheme, why, JSON.stringify(data)].join(" "))
    }
    const composer = async () => {
      await el(".phx-connected #composer-input").waitFor()
      await el("#loading-history").waitFor({state: "detached"})
    }
    const names = () => el("#composer-chips [data-chip=file]").evaluateAll(chips =>
      chips.map(chip => chip.querySelector(".text-ink").textContent.trim()).sort())
    try {
      await tab.goto(page.url())
      await composer()
      check(!await el("#composer-image-picker").getAttribute("accept"), "Picker hides file types")
      // Zeros deflate a thousandfold, as the padding in a recording does.
      const megabytes = phone ? 12 : 160
      await el("#composer-image-picker").evaluate((input, megabytes) => {
        const zeros = new Uint8Array(1e6)
        const noise = crypto.getRandomValues(new Uint8Array(60000))
        const gif = new Uint8Array(9e6)
        gif.set(new TextEncoder().encode("GIF89a"))
        const data = new DataTransfer()
        for (const file of [
          new File([noise, ...Array(megabytes).fill(zeros)], "Screen Recording.mov", {type: "video/quicktime"}),
          new File(["PK\x03\x04", noise], "source.zip", {type: "application/zip"}),
          new File(["defmodule Sample do\nend\n"], "sample.ex"),
          new File([], "empty.log"),
          new File([], "empty.svg", {type: "image/svg+xml"}),
          new File(["<!-- Generator: Illustrator -->\n<!DOCTYPE svg>\n<svg></svg>"], "logo.svg", {type: "image/svg+xml"}),
          new File([noise], "IMG_0042.HEIC", {type: "image/heic"}),
          new File([gif], "long.gif", {type: "image/gif"})
        ]) data.items.add(file)
        input.files = data.files
        input.dispatchEvent(new Event("change", {bubbles: true}))
      }, megabytes)
      await el("[data-uploading-file] progress").first().waitFor()
      await tab.screenshot({path: proof + "/wave14-uploading-" + width + "-" + colorScheme + ".png"})
      await tab.waitForFunction(() => document.querySelectorAll("#composer-chips [data-chip=file]").length === 6)
      await el("#composer[data-uploading=false]").waitFor()
      const attached = ["IMG_0042.HEIC", "Screen Recording.mov", "logo.svg", "long.gif", "sample.ex", "source.zip"]
      check(attached.join() === (await names()).join(), "Chips", await names())
      const alerts = await el("#composer-shelf [role=alert]").allTextContents()
      check(alerts.join() === "Empty file,Empty file", "Attachment refused", alerts)
      const size = el("#composer-chips [data-chip=file]").filter({hasText: "Screen Recording"}).locator(".text-caption .truncate")
      check(await size.evaluate(s => s.clientWidth > 0 && s.scrollWidth <= s.clientWidth), "Size cut off", await size.textContent())
      check(sockets.page === 1 && sockets.uploads === 1, "Socket dropped during upload", sockets)
      check(await el("#composer-send").isEnabled(), "Send stays disabled")
      check(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "Page overflow")
      await tab.screenshot({path: proof + "/wave14-attached-" + width + "-" + colorScheme + ".png"})
      await tab.reload()
      await composer()
      await tab.waitForFunction(() => document.querySelectorAll("#composer-chips [data-chip=file]").length === 6)
      check(attached.join() === (await names()).join(), "Chips after reload", await names())
      for (const name of attached) {
        const remove = el("#composer-chips").getByRole("button", {name: "Remove " + name})
        phone ? await remove.tap() : await remove.click()
        await remove.waitFor({state: "detached"})
      }
    } finally {
      await tab.close()
    }
  }
}
